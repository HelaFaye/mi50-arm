#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/armbian/image/overlay/usr/local/sbin/mi50-set-power-cap"
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
SYSFS="$WORK/sys"
export MI50_SYSFS_ROOT="$SYSFS"

pass() {
  printf 'ok - %s\n' "$1"
}
reset_sysfs() {
  rm -rf -- "$SYSFS"
  mkdir -p "$SYSFS/bus/pci/devices"
}
make_device() {
  local bdf=$1 vendor=$2 device=$3 path
  path="$SYSFS/bus/pci/devices/$bdf"
  mkdir -p "$path"
  printf '%s\n' "$vendor" > "$path/vendor"
  printf '%s\n' "$device" > "$path/device"
  printf '%s\n' "$path"
}

# The boot-time script must select the exact MI50 PCI ID through the normal
# sysfs device tree and modify only that device's hwmon power cap.
reset_sysfs
GPU=$(make_device 0004:41:00.0 0x1002 0x66a1)
OTHER=$(make_device 0004:42:00.0 0x1002 0x66a0)
mkdir -p "$GPU/hwmon/hwmon0" "$OTHER/hwmon/hwmon0"
printf '250000000\n' > "$GPU/hwmon/hwmon0/power1_cap"
printf '300000000\n' > "$GPU/hwmon/hwmon0/power1_cap_max"
printf '100000000\n' > "$GPU/hwmon/hwmon0/power1_cap_min"
printf '111000000\n' > "$OTHER/hwmon/hwmon0/power1_cap"
OUT=$(MI50_POWER_CAP_UW=165000000 "$SCRIPT" 2>&1)
[[ "$(<"$GPU/hwmon/hwmon0/power1_cap")" == 165000000 ]]
[[ "$(<"$OTHER/hwmon/hwmon0/power1_cap")" == 111000000 ]]
[[ "$OUT" == *'0004:41:00.0 set to 165000000 microwatts'* ]]
pass "writes configured cap to MI50 and leaves other Vega 20 device unchanged"

# A system without an MI50 must be a clean no-op.
reset_sysfs
OTHER=$(make_device 0000:01:00.0 0x1234 0x5678)
OUT=$(MI50_POWER_CAP_UW=165000000 "$SCRIPT" 2>&1)
[[ "$OUT" == *'no AMD 1002:66a1 device found; nothing to do'* ]]
pass "no matching GPU is a safe no-op"

# An MI50 without hwmon power-cap support must not cause a boot failure.
reset_sysfs
GPU=$(make_device 0004:41:00.0 0x1002 0x66a1)
OUT=$(MI50_POWER_CAP_UW=165000000 "$SCRIPT" 2>&1)
[[ "$OUT" == *'found '"$GPU"' but no power1_cap attribute'* ]]
pass "MI50 without a power1_cap attribute is handled without failing"

# Respect a hardware-reported minimum rather than attempting an unsupported cap.
reset_sysfs
GPU=$(make_device 0004:41:00.0 0x1002 0x66a1)
mkdir -p "$GPU/hwmon/hwmon0"
printf '250000000\n' > "$GPU/hwmon/hwmon0/power1_cap"
printf '180000000\n' > "$GPU/hwmon/hwmon0/power1_cap_min"
OUT=$(MI50_POWER_CAP_UW=165000000 "$SCRIPT" 2>&1)
[[ "$(<"$GPU/hwmon/hwmon0/power1_cap")" == 250000000 ]]
[[ "$OUT" == *'is below supported minimum 180000000'* ]]
pass "configured cap below supported minimum is rejected without writing"

# Respect a hardware-reported maximum.
reset_sysfs
GPU=$(make_device 0004:41:00.0 0x1002 0x66a1)
mkdir -p "$GPU/hwmon/hwmon0"
printf '250000000\n' > "$GPU/hwmon/hwmon0/power1_cap"
printf '150000000\n' > "$GPU/hwmon/hwmon0/power1_cap_max"
OUT=$(MI50_POWER_CAP_UW=165000000 "$SCRIPT" 2>&1)
[[ "$(<"$GPU/hwmon/hwmon0/power1_cap")" == 250000000 ]]
[[ "$OUT" == *'exceeds supported maximum 150000000'* ]]
pass "configured cap above supported maximum is rejected without writing"

# Setting the cap to zero disables the policy and must not touch sysfs.
reset_sysfs
GPU=$(make_device 0004:41:00.0 0x1002 0x66a1)
mkdir -p "$GPU/hwmon/hwmon0"
printf '250000000\n' > "$GPU/hwmon/hwmon0/power1_cap"
OUT=$(MI50_POWER_CAP_UW=0 "$SCRIPT" 2>&1)
[[ "$(<"$GPU/hwmon/hwmon0/power1_cap")" == 250000000 ]]
[[ "$OUT" == *'disabled (MI50_POWER_CAP_UW=0)'* ]]
pass "zero disables power-cap writes"

# Invalid values must fail explicitly before inspecting/writing sysfs.
if OUT=$(MI50_POWER_CAP_UW=not-a-number "$SCRIPT" 2>&1); then
  printf 'FAIL: invalid power-cap value unexpectedly succeeded\n' >&2
  exit 1
else
  RC=$?
fi
[[ "$RC" -eq 2 ]]
[[ "$OUT" == *'invalid MI50_POWER_CAP_UW=not-a-number'* ]]
pass "invalid power-cap value is rejected with status 2"

printf 'PASS: MI50 power-cap sysfs fixtures (7/7)\n'
