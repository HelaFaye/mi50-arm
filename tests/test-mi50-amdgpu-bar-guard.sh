#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2001
# Exercises scripts/mi50-amdgpu-bar-guard.sh against a fake sysfs tree and a
# mock modprobe. No hardware needed.
#   ./tests/test-mi50-amdgpu-bar-guard.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
GUARD=$HERE/../scripts/mi50-amdgpu-bar-guard.sh
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
T_PASS=0; T_FAIL=0

cat > "$WORK/modprobe" <<'M'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_LOG"
M
chmod +x "$WORK/modprobe"

# mkdev <root> <bdf> <vendor> <device> <bar0-start> [resize-bitmask]
# BAR0 size is 16 GiB, as on the card in the hardware report.
mkdev() {
  local root=$1 bdf=$2 vendor=$3 device=$4 start=$5 bitmask=${6:-}
  local dev=$root/sys/bus/pci/devices/$bdf
  mkdir -p "$dev"
  echo "$vendor" > "$dev/vendor"
  echo "$device" > "$dev/device"
  printf '0x%016x 0x%016x 0x000000000014220c\n' "$start" $(( start + 0x400000000 - 1 )) > "$dev/resource"
  if [ -n "$bitmask" ]; then
    echo "$bitmask" > "$dev/resource0_resize"
  fi
}

# run <name> <root> <cmdline> -> sets RC, OUT, CALLS
run() {
  local root=$2
  : > "$root/modprobe.log"
  OUT=$(MI50_SYSFS_ROOT=$root/sys MI50_PROC_CMDLINE=$root/cmdline MI50_KMSG=$root/kmsg \
        MI50_MODPROBE=$WORK/modprobe MOCK_LOG=$root/modprobe.log \
        bash "$GUARD" opt1=1 2>&1)
  RC=$?
  CALLS=$(cat "$root/modprobe.log")
}

check() {
  if eval "$2"; then T_PASS=$((T_PASS+1)); echo "PASS: $1"
  else T_FAIL=$((T_FAIL+1)); echo "FAIL: $1"; echo "  rc=$RC calls=[$CALLS]"; echo "$OUT" | sed 's/^/  | /'; fi
}

new_root() {
  local r=$WORK/$1; mkdir -p "$r/sys/bus/pci/devices"; echo "${2:-quiet}" > "$r/cmdline"; : > "$r/kmsg"; echo "$r"
}

# 1. BAR0 assigned: amdgpu loads with its options, and no resize is attempted.
R=$(new_root assigned); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0x900000000 0000000000003f00
run assigned "$R" quiet
check "assigned BAR0 loads amdgpu" '[ "$RC" -eq 0 ] && [ "$CALLS" = "--ignore-install amdgpu opt1=1" ]'
check "assigned BAR0 is left alone" '[ "$(cat "$R/sys/bus/pci/devices/0000:03:00.0/resource0_resize")" = 0000000000003f00 ]'

# 2. The hardware report: unassigned 16 GiB BAR0, no Resizable BAR.
R=$(new_root norebar); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0
run norebar "$R" quiet
check "no-ReBAR card blocks amdgpu" '[ "$RC" -ne 0 ] && [ -z "$CALLS" ]'
check "no-ReBAR message names the VBIOS fix" 'grep -q "no Resizable BAR capability" <<<"$OUT" && grep -q "16384 MiB" <<<"$OUT"'
check "no-ReBAR message reaches the kernel log" 'grep -q "^<4>mi50-amdgpu-bar-guard: 0000:03:00.0: BAR0" "$R/kmsg"'

# 3. Resizable BAR offering 256 MiB (bit 8): the guard writes 8, the fake
# kernel then assigns a 256 MiB BAR0, and amdgpu loads. resource and
# resource0_resize are FIFOs, so every open by the guard pairs with one step of
# the fake kernel below, in order, without timing assumptions.
R=$(new_root rebar); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0
DEV=$R/sys/bus/pci/devices/0000:03:00.0
rm "$DEV/resource"; mkfifo "$DEV/resource" "$DEV/resource0_resize"
(
  printf '0x%016x 0x%016x 0x000000000014220c\n' 0 $(( 0x400000000 - 1 )) > "$DEV/resource"
  echo 0000000000003f00 > "$DEV/resource0_resize"
  read -r written < "$DEV/resource0_resize"
  echo "$written" > "$DEV/resize-written"
  printf '0x%016x 0x%016x 0x000000000014220c\n' 0x900000000 $(( 0x900000000 + 0x10000000 - 1 )) > "$DEV/resource"
) &
FAKE_KERNEL=$!
run rebar "$R" quiet
wait "$FAKE_KERNEL"
check "ReBAR card is shrunk to 256 MiB" '[ "$(cat "$DEV/resize-written" 2>/dev/null)" = 8 ]'
check "ReBAR card loads amdgpu after the resize" '[ "$RC" -eq 0 ] && [ "$CALLS" = "--ignore-install amdgpu opt1=1" ] && grep -q "now assigned (256 MiB)" <<<"$OUT"'

# 4. Resizable BAR present but the resize does not get BAR0 an address.
R=$(new_root stuck); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0 0000000000003f00
run stuck "$R" quiet
check "failed resize blocks amdgpu" '[ "$RC" -ne 0 ] && [ -z "$CALLS" ] && grep -q "could not be shrunk" <<<"$OUT"'
check "failed resize still wrote 8" '[ "$(cat "$R/sys/bus/pci/devices/0000:03:00.0/resource0_resize")" = 8 ]'

# 5. Resizable BAR without a 256 MiB size: no write, blocked.
R=$(new_root nosize); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0 0000000000003c00
run nosize "$R" quiet
check "missing 256 MiB size is not written" '[ "$(cat "$R/sys/bus/pci/devices/0000:03:00.0/resource0_resize")" = 0000000000003c00 ] && [ "$RC" -ne 0 ] && [ -z "$CALLS" ]'

# 6. mi50.bar_resize=off: checks but never writes.
R=$(new_root noresize "quiet mi50.bar_resize=off"); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0 0000000000003f00
run noresize "$R"
check "bar_resize=off never writes resource0_resize" '[ "$(cat "$R/sys/bus/pci/devices/0000:03:00.0/resource0_resize")" = 0000000000003f00 ] && [ "$RC" -ne 0 ] && [ -z "$CALLS" ]'

# 7. mi50.bar_guard=off: loads amdgpu even with BAR0 unassigned.
R=$(new_root off "quiet mi50.bar_guard=off"); mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0
run off "$R"
check "bar_guard=off loads amdgpu" '[ "$RC" -eq 0 ] && [ "$CALLS" = "--ignore-install amdgpu opt1=1" ]'

# 8. Other devices are ignored, and one bad MI50 among good ones still blocks.
R=$(new_root mixed)
mkdev "$R" 0002:21:00.0 0x8086 0x272b 0
mkdev "$R" 0000:03:00.0 0x1002 0x66a1 0x900000000
mkdev "$R" 0001:13:00.0 0x1002 0x66a1 0
run mixed "$R" quiet
check "non-AMD devices are ignored and any bad MI50 blocks" '[ "$RC" -ne 0 ] && [ -z "$CALLS" ] && grep -q "0001:13:00.0" <<<"$OUT" && ! grep -q "0002:21:00.0" <<<"$OUT"'

echo "passed=$T_PASS failed=$T_FAIL"
[ "$T_FAIL" -eq 0 ]
