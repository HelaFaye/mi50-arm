#!/bin/bash
# modprobe install hook for amdgpu on RK3588 (docs/HARDWARE.md, BAR fit).
#
# Installed as /usr/local/sbin/mi50-amdgpu-bar-guard and wired up by
# /etc/modprobe.d/mi50-amdgpu-bar-guard.conf:
#   install amdgpu /usr/local/sbin/mi50-amdgpu-bar-guard $CMDLINE_OPTS
#
# Before amdgpu loads, every Vega 20 card must have its VRAM BAR (BAR0)
# assigned. When BAR0 is unassigned and the card has a Resizable BAR
# capability, shrink BAR0 to 256 MiB (resource0_resize = 8) while no driver is
# bound. When it still has no address, do not load amdgpu: with BAR0
# unassigned, amdgpu has been observed to treat the card as an SR-IOV virtual
# function and spin in the xgpu mailbox for the whole boot.
#
# Kernel command line overrides:
#   mi50.bar_guard=off   load amdgpu without any check or resize
#   mi50.bar_resize=off  check, but never write resource0_resize
#
# MI50_SYSFS_ROOT, MI50_PROC_CMDLINE, MI50_KMSG and MI50_MODPROBE exist for
# tests; on a real system they keep their defaults.

SYSFS=${MI50_SYSFS_ROOT:-/sys}
CMDLINE_FILE=${MI50_PROC_CMDLINE:-/proc/cmdline}
KMSG=${MI50_KMSG:-/dev/kmsg}
MODPROBE=${MI50_MODPROBE:-/sbin/modprobe}
RESIZE_MIB_LOG2=8

say() {
  printf 'mi50-amdgpu-bar-guard: %s\n' "$*" >&2
  { printf '<4>mi50-amdgpu-bar-guard: %s\n' "$*" > "$KMSG"; } 2>/dev/null || true
}

load_amdgpu() {
  "$MODPROBE" --ignore-install amdgpu "$@"
}

cmdline=$(cat "$CMDLINE_FILE" 2>/dev/null || true)
case " $cmdline " in
  *" mi50.bar_guard=off "*)
    say 'mi50.bar_guard=off: loading amdgpu without checking BAR0'
    load_amdgpu "$@"
    exit $?;;
esac
allow_resize=1
case " $cmdline " in
  *" mi50.bar_resize=off "*) allow_resize=0;;
esac

# Prints "unassigned <size>" or "assigned <size>" for BAR0, from sysfs resource.
bar0_state() {
  local start end flags
  read -r start end flags < "$1/resource" || return 1
  if [ $((flags)) -eq 0 ]; then
    echo absent 0
  elif [ $((start)) -eq 0 ]; then
    echo unassigned $(( end - start + 1 ))
  else
    echo assigned $(( end - start + 1 ))
  fi
}

mib() { echo "$(( $1 / 1048576 )) MiB"; }

blocked=0
for dev in "$SYSFS"/bus/pci/devices/*; do
  if [ ! -r "$dev/vendor" ] || [ ! -r "$dev/device" ]; then continue; fi
  [ "$(cat "$dev/vendor")" = 0x1002 ] || continue
  case "$(cat "$dev/device")" in
    0x66a0|0x66a1|0x66a2|0x66a3|0x66a7|0x66af) ;;
    *) continue;;
  esac
  bdf=$(basename "$dev")
  if ! out=$(bar0_state "$dev"); then
    say "$bdf: cannot read BAR0 state; not loading amdgpu"
    blocked=1
    continue
  fi
  read -r state size <<<"$out"
  [ "$state" = unassigned ] || continue

  if [ -e "$dev/resource0_resize" ] && [ "$allow_resize" -eq 1 ]; then
    # The kernel prints the supported-size bitmask as bare hex (%016llx).
    supported=$(cat "$dev/resource0_resize" 2>/dev/null || true)
    supported=${supported#0x}
    [[ "$supported" =~ ^[0-9a-fA-F]+$ ]] || supported=0
    if [ $(( (16#$supported >> RESIZE_MIB_LOG2) & 1 )) -eq 1 ]; then
      say "$bdf: BAR0 ($(mib "$size")) is unassigned; shrinking it to 256 MiB through Resizable BAR"
      if { echo "$RESIZE_MIB_LOG2" > "$dev/resource0_resize"; } 2>/dev/null \
          && out=$(bar0_state "$dev"); then
        read -r state size <<<"$out"
      else
        say "$bdf: writing resource0_resize failed"
      fi
    else
      say "$bdf: Resizable BAR does not offer 256 MiB (supported-size bitmask $supported)"
    fi
  fi

  if [ "$state" = unassigned ]; then
    if [ -e "$dev/resource0_resize" ]; then
      reason='BAR0 could not be shrunk into the PCIe window'
    else
      reason='the card has no Resizable BAR capability, so BAR0 cannot be shrunk; a VBIOS with Resizable BAR is required (docs/HARDWARE.md#vbios)'
    fi
    say "$bdf: BAR0 ($(mib "$size")) has no address: $reason. Not loading amdgpu; boot with mi50.bar_guard=off to load it anyway."
    blocked=1
  else
    say "$bdf: BAR0 is now assigned ($(mib "$size"))"
  fi
done

[ "$blocked" -eq 0 ] || exit 1
load_amdgpu "$@"
