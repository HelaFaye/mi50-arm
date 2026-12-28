#!/usr/bin/env bash
# check-mi50.sh - diagnose an AMD Instinct MI50 (Vega 20 / gfx906) on an ARM64 host.
# Read-only: it changes nothing. Run as root for full output.
#
#   sudo ./scripts/check-mi50.sh
#
# Each check prints PASS / WARN / FAIL with a reason. Work through the first
# FAIL before anything else: later layers depend on earlier ones.
#
# Testing: CHECK_ROOT=/some/fake/root makes every /sys, /proc, /dev, /boot and
# /lib/firmware path relative to that directory (see tests/). lspci, dmesg,
# vulkaninfo and rocminfo are looked up on PATH, so they can be mocked too.
# Exit status: 0 = no FAIL, 1 = at least one FAIL, 2 = no GPU found.

set -u

R=${CHECK_ROOT:-}
FAILS=0
pass() { printf '  [PASS] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILS=$((FAILS+1)); }
hdr()  { printf '\n== %s ==\n' "$*"; }
human() { # bytes -> "N GiB/MiB/KiB"
  local b=$1
  if   [ "$b" -ge $((1<<30)) ]; then echo "$((b>>30)) GiB"
  elif [ "$b" -ge $((1<<20)) ]; then echo "$((b>>20)) MiB"
  else echo "$((b>>10)) KiB"; fi
}

[ -n "$R" ] || [ "$(id -u)" -eq 0 ] || echo "Note: not root; lspci capabilities and dmesg may be incomplete."

hdr "Host"
ARCH=${CHECK_ARCH:-$(uname -m)}
echo "  arch:   $ARCH"
echo "  kernel: ${CHECK_KREL:-$(uname -r)}"
KREL=${CHECK_KREL:-$(uname -r)}
MODEL=""
[ -r "$R/proc/device-tree/model" ] && MODEL=$(tr -d '\0' <"$R/proc/device-tree/model")
[ -n "$MODEL" ] && echo "  board:  $MODEL"
if [ -e "$R/sys/firmware/acpi/tables/DSDT" ]; then BOOT=ACPI; else BOOT=DT; fi
echo "  boot:   $BOOT"
[ "$ARCH" = aarch64 ] || warn "not an aarch64 host; this script targets ARM64"

hdr "PCIe device"
if ! command -v lspci >/dev/null; then fail "lspci missing: apt install pciutils"; exit 1; fi
# Vega 20: 66a0/66a1 (MI50/MI60/Pro VII), 66a2, 66a3, 66a7, 66af (Radeon VII)
GPU=$(lspci -D -nn -d 1002: | grep -iE '\[1002:66a[0-9a-f]\]' | head -n1 | cut -d' ' -f1)
if [ -z "$GPU" ]; then
  fail "no Vega 20 device on the bus. Check adapter, cable, and that the GPU PSU was on BEFORE the board booted."
  echo "  dmesg hints:"; dmesg 2>/dev/null | grep -iE 'pcie|link' | tail -n 10 | sed 's/^/    /'
  exit 2
fi
DEV=$R/sys/bus/pci/devices/$GPU
if [ ! -d "$DEV" ]; then
  fail "PCI sysfs device path missing: $DEV"
  exit 1
fi
# Capture once so the BAR, probe and mailbox gates use the same boot evidence.
DMESG_OUTPUT=$(dmesg 2>/dev/null || true)
SYS_VENDOR=$(cat "$DEV/vendor" 2>/dev/null || true)
SYS_DEVICE=$(cat "$DEV/device" 2>/dev/null || true)
if [ "$SYS_VENDOR" != 0x1002 ]; then
  fail "PCI sysfs vendor mismatch at $DEV: expected 0x1002, found ${SYS_VENDOR:-unreadable}"
  exit 1
fi
case "$SYS_DEVICE" in
  0x66a0|0x66a1|0x66a2|0x66a3|0x66a7|0x66af)
    pass "PCI sysfs path $DEV reports vendor=$SYS_VENDOR device=$SYS_DEVICE";;
  *)
    fail "PCI sysfs device mismatch at $DEV: unsupported Vega 20 device ID ${SYS_DEVICE:-unreadable}"
    exit 1;;
esac
pass "found $(lspci -s "$GPU" -nn | cut -d' ' -f2-)"

PCI_DETAIL=$(lspci -D -s "$GPU" -vvv 2>/dev/null || true)
CONTROL_LINE=$(printf '%s\n' "$PCI_DETAIL" | awk '/^[[:space:]]*Control:/ { print; exit }')
if [ -n "$CONTROL_LINE" ]; then
  echo "  PCI command: $CONTROL_LINE"
  case "$CONTROL_LINE" in
    *"Mem-"*) fail "PCI memory decoding is disabled; BAR MMIO reads cannot be trusted";;
  esac
else
  warn "PCI Command register could not be read through lspci"
fi
for BAR_INDEX in 0 2 5; do
  RESOURCE_LINE=$(awk -v n=$((BAR_INDEX + 1)) 'NR == n { print; exit }' "$DEV/resource" 2>/dev/null)
  echo "  BAR$BAR_INDEX raw resource: ${RESOURCE_LINE:-unavailable}"
  RESIZE_FILE="$DEV/resource${BAR_INDEX}_resize"
  if [ -r "$RESIZE_FILE" ]; then
    echo "  BAR$BAR_INDEX Resizable BAR size mask: $(cat "$RESIZE_FILE")"
  fi
done

BAR5_RESOURCE=$(awk 'NR == 6 { print; exit }' "$DEV/resource" 2>/dev/null)
read -r BAR5_START BAR5_END BAR5_FLAGS <<<"$BAR5_RESOURCE"
if [ -n "$BAR5_START" ] && [ -n "$BAR5_END" ] && [ -n "$BAR5_FLAGS" ]; then
  if [ "$((BAR5_START))" -eq 0 ] || [ "$((BAR5_END))" -eq 0 ] || [ "$((BAR5_FLAGS))" -eq 0 ]; then
    fail "BAR5 AMDGPU register-MMIO window is not assigned (start=$BAR5_START end=$BAR5_END flags=$BAR5_FLAGS)"
  else
    pass "BAR5 AMDGPU register-MMIO window is assigned ($BAR5_START-$BAR5_END flags=$BAR5_FLAGS)"
  fi
else
  warn "BAR5 resource details are unreadable; cannot verify the AMDGPU register-MMIO window"
fi

ENDPOINT_CAP=$(printf '%s\n' "$PCI_DETAIL" | awk '/LnkCap:/ { sub(/^[[:space:]]*/, ""); print; exit }')
[ -n "$ENDPOINT_CAP" ] && echo "  Endpoint capability: $ENDPOINT_CAP"

# An endpoint behind a PCIe switch reports its downstream link. The RK3588
# limit must be evaluated at the highest upstream PCI bridge in the sysfs
# ancestry, not from the GPU endpoint's LnkCap/LnkSta fields.
UPSTREAM_PORT=""
SCAN_PATH=$(readlink -f "$DEV" 2>/dev/null || true)
while [ -n "$SCAN_PATH" ] && [ "$SCAN_PATH" != "/" ]; do
  COMPONENT=${SCAN_PATH##*/}
  if [[ "$COMPONENT" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ ]]; then
    PARENT_CLASS=$(cat "$R/sys/bus/pci/devices/$COMPONENT/class" 2>/dev/null || true)
    if [ "$PARENT_CLASS" = "0x060400" ]; then
      UPSTREAM_PORT=$COMPONENT
    fi
  fi
  NEXT_PATH=${SCAN_PATH%/*}
  [ "$NEXT_PATH" != "$SCAN_PATH" ] || break
  SCAN_PATH=$NEXT_PATH
done

if [ -n "$UPSTREAM_PORT" ]; then
  LNK=$(lspci -D -s "$UPSTREAM_PORT" -vv 2>/dev/null | grep -E 'LnkSta:' | head -n1 | sed 's/^[[:space:]]*//')
  [ -n "$LNK" ] && echo "  Upstream root port $UPSTREAM_PORT: $LNK"
  LINK_SPEED=$(sed -n 's/.*Speed \([^,]*\).*/\1/p' <<<"$LNK")
  LINK_WIDTH=$(sed -n 's/.*Width x\([0-9][0-9]*\).*/\1/p' <<<"$LNK")
  if [ -z "$LNK" ]; then
    warn "could not read upstream root-port link status (run as root)"
  elif [ "$LINK_SPEED" = "8GT/s" ] && [ "$LINK_WIDTH" = "4" ]; then
    pass "upstream link is Gen3 x4 (RK3588 target)"
  elif [ "$LINK_SPEED" = "8GT/s" ] && [[ "$LINK_WIDTH" =~ ^[1-3]$ ]]; then
    warn "upstream Gen3 link width is x$LINK_WIDTH; expected x4 (check adapter, cable, power, and root-port negotiation)"
  elif [ "$LINK_SPEED" = "8GT/s" ]; then
    warn "upstream Gen3 link width could not be verified as x4"
  elif [ "$LINK_SPEED" = "2.5GT/s" ] || [ "$LINK_SPEED" = "5GT/s" ]; then
    warn "upstream link trained below Gen3; check cable length/quality, reseat, or try a redriver adapter"
  elif [ "$LINK_SPEED" = "16GT/s" ]; then
    warn "upstream root-port link reports Gen4, above the RK3588 Gen3 target"
  else
    warn "upstream root-port link status does not match the expected Gen3 x4 target"
  fi
else
  warn "could not identify the upstream PCIe root port; endpoint link capability is not used to grade the RK3588 host link"
fi

hdr "BAR assignment (most common blocker on RK3588)"
BAD=0; BAR_UNASSIGNED_LIST=""; i=0
while read -r start end flags && [ $i -lt 6 ]; do
  if [ "$((flags))" -ne 0 ]; then
    size=$(( end - start + 1 ))
    if [ "$((start))" -eq 0 ] || [ "$((end))" -eq 0 ]; then
      fail "BAR$i ($(human "$size")) is NOT assigned"
      BAR_UNASSIGNED_LIST="$BAR_UNASSIGNED_LIST $i"
      BAD=1
    else
      echo "  BAR$i: $start  $(human "$size")"
    fi
  fi
  i=$((i+1))
done < "$DEV/resource"
lspci -D -s "$GPU" -vv 2>/dev/null | grep -iE 'Region [0-9]|Resizable BAR|BAR [0-9]: current|supported:' | sed 's/^/  /'
# Some host bridges expose an unassigned BAR as an all-zero sysfs resource,
# including a zero flags field. In that case the kernel's explicit assignment
# failure is the authoritative fallback.
BAR_FAILURES=$(printf '%s\n' "$DMESG_OUTPUT" | grep -iE "pci[[:space:]]+$GPU: BAR [0-5].*(no space|not assigned|can't assign|failed to assign)" || true)
if [ -n "$BAR_FAILURES" ]; then
  while IFS= read -r BAR_LINE; do
    BAR_INDEX=$(sed -n 's/.*BAR \([0-5]\)\(:\|[[:space:]]\).*/\1/p' <<<"$BAR_LINE")
    if [ -n "$BAR_INDEX" ] && [[ " $BAR_UNASSIGNED_LIST " != *" $BAR_INDEX "* ]]; then
      fail "BAR$BAR_INDEX allocation failure reported by the kernel: $BAR_LINE"
      BAR_UNASSIGNED_LIST="$BAR_UNASSIGNED_LIST $BAR_INDEX"
      BAD=1
    fi
  done <<<"$BAR_FAILURES"
fi

if [ "$BAD" -eq 1 ]; then
  cat <<MSG

  The pinned RK3588 PCIe 3.0 x4 device-tree entry reserves a 1 GiB 64-bit
  prefetchable outbound window. A fixed 16/32 GiB VRAM BAR cannot fit that
  window. Check raw BAR sizes, ReBAR masks and VBIOS before choosing a remedy;
  BAR5 register MMIO is a separate resource from the VRAM BAR0.
   1. Resizable BAR (needs kernel >= 6.1, no driver bound):
        cat $DEV/resource0_resize           # bitmask; bit N = 2^N MiB supported
        echo $GPU > /sys/bus/pci/drivers/amdgpu/unbind   # only if bound
        echo 8 > $DEV/resource0_resize      # 256 MiB
        echo $GPU > /sys/bus/pci/drivers/amdgpu/bind
   2. A VBIOS that exposes a small BAR (docs/HARDWARE.md).
MSG
  if [ -e "$DEV/resource0_resize" ]; then
    pass "resource0_resize exists: supported-size bitmask $(cat "$DEV/resource0_resize")"
  else
    warn "no resource0_resize: card shows no Resizable BAR capability, or kernel < 6.1"
  fi
fi

hdr "VBIOS"
# Known MI50 32 GB VBIOSes (community VBIOS comparison, see docs/HARDWARE.md#vbios).
# vbios_version only exists once amdgpu has bound to the card.
VB=""
[ -r "$DEV/vbios_version" ] && VB=$(cat "$DEV/vbios_version")
REBAR=$(lspci -s "$GPU" -vv 2>/dev/null | grep -c 'Resizable BAR')
case "$VB" in
  113-D1631711-100)
    if [ "$BAD" -eq 1 ]; then
      fail "VBIOS $VB has no Resizable BAR and a 16 GiB BAR0: it can't fit this window. A VBIOS with Resizable BAR is needed (113-D1631700-111 or 113-D1640200-043; docs/HARDWARE.md#vbios)"
    else
      warn "VBIOS $VB: no Resizable BAR, and Vulkan sees only 16 GiB of VRAM with it (HIP sees all 32)"
    fi;;
  113-D1631700-111|113-D1640200-043|113-D163A1XT-045)
    pass "VBIOS $VB supports Resizable BAR: BAR0 can be shrunk to 256 MiB";;
  "")
    if [ "$REBAR" -gt 0 ]; then
      echo "  VBIOS version unreadable (amdgpu not bound), but the card has a Resizable BAR capability"
    else
      echo "  VBIOS version unreadable (amdgpu not bound). Without Resizable BAR the BAR can't be shrunk; check the VBIOS with amdvbflash -i on an x86 machine"
    fi;;
  *)
    echo "  VBIOS $VB: not in the table in docs/HARDWARE.md#vbios";;
esac

hdr "Coherency / IOMMU"
if [ -L "$DEV/iommu_group" ]; then
  echo "  IOMMU group: $(basename "$(readlink "$DEV/iommu_group")")"
else
  echo "  no IOMMU group (SMMU disabled, not described, or iommu.passthrough)"
fi
COH=unknown
if [ "$BOOT" = DT ]; then
  # Like the kernel's of_dma_is_coherent(): find the nearest sysfs ancestor with a
  # DT node, then look for "dma-coherent" on that node or any DT parent.
  p=$(readlink -f "$DEV" 2>/dev/null)
  while [ -n "$p" ] && [ "$p" != / ] && [ "$p" != "$R" ] && [ ! -e "$p/of_node" ]; do
    p=$(dirname "$p")
  done
  if [ -e "$p/of_node" ]; then
    COH=no
    n=$(readlink -f "$p/of_node")
    while [ -n "$n" ] && [ "$n" != / ]; do
      [ -e "$n/dma-coherent" ] && { COH=yes; break; }
      case "$n" in */devicetree/base) break;; esac
      n=$(dirname "$n")
    done
  fi
fi
case "$COH" in
  no)  warn "PCIe host bridge is NOT DMA-coherent: needs patches/0001 (docs/KERNEL.md); VFIO passthrough impossible";;
  yes) pass "PCIe host bridge is DMA-coherent";;
  *)   echo "  coherency: could not determine (ACPI boot or no DT node). RK3588 is non-coherent.";;
esac

hdr "Kernel driver"
DRV=""
[ -L "$DEV/driver" ] && DRV=$(basename "$(readlink "$DEV/driver")")
case "$DRV" in
  amdgpu)   pass "amdgpu is bound";;
  vfio-pci) fail "vfio-pci is bound. Remove vfio-pci.ids= and 'blacklist amdgpu' (docs/BLUEPRINT-REVIEW.md)";;
  "")       fail "no driver bound (see dmesg section below)";;
  *)        warn "bound to $DRV";;
esac
if [ "$DRV" = amdgpu ]; then
  if printf '%s\n' "$DMESG_OUTPUT" | grep -Eq "\[drm\] Initialized amdgpu .* for $GPU([[:space:]]|$)"; then
    pass "AMDGPU initialization completion marker found for $GPU"
  else
    fail "AMDGPU initialization completion marker is absent: amdgpu is bound but [drm] Initialized amdgpu is missing for $GPU"
  fi
fi
CFG=""
if [ -r "$R/boot/config-$KREL" ]; then CFG=$(cat "$R/boot/config-$KREL")
elif [ -r "$R/proc/config.gz" ]; then CFG=$(zcat "$R/proc/config.gz")
fi
if [ -n "$CFG" ]; then
  for opt in CONFIG_DRM_AMDGPU CONFIG_HSA_AMD CONFIG_DRM_AMDGPU_USERPTR; do
    v=$(printf '%s\n' "$CFG" | grep -E "^$opt=" | cut -d= -f2)
    case "$v" in y|m) pass "$opt=$v";; *) fail "$opt not set (required; docs/KERNEL.md)";; esac
  done
  v=$(printf '%s\n' "$CFG" | grep -E "^CONFIG_HSA_AMD_SVM=" | cut -d= -f2)
  if [ "$v" = y ]; then pass "CONFIG_HSA_AMD_SVM=y"; else warn "CONFIG_HSA_AMD_SVM not set (optional; needs CONFIG_DEVICE_PRIVATE)"; fi
else
  warn "no /boot/config-$KREL or /proc/config.gz; can't check CONFIG_HSA_AMD (KFD), which ROCm needs"
fi
if compgen -G "$R/lib/firmware/amdgpu/vega20_*" >/dev/null; then
  pass "vega20 firmware present"
else
  fail "vega20 firmware missing: install firmware-amd-graphics (Debian) / linux-firmware (Ubuntu)"
fi

hdr "dmesg (amdgpu / kfd / pcie errors)"
if [ -n "$DMESG_OUTPUT" ]; then
  printf '%s\n' "$DMESG_OUTPUT" | grep -iE 'amdgpu|kfd|AER|BAR [0-9]|no space for|failed to assign|SError|Unhandled fault|alignment|arm-smmu' \
    | tail -n 40 | sed 's/^/  /'
  if printf '%s\n' "$DMESG_OUTPUT" | grep -qiE 'ring .* test failed|IB test failed|ring .* timeout'; then
    fail "ring/IB test failures: classic non-coherency symptom (docs/KERNEL.md)"
  fi
  if printf '%s\n' "$DMESG_OUTPUT" | grep -Fq 'ACK should not assert'; then
    fail "AMDGPU SR-IOV mailbox acknowledgement remains asserted (xgpu_ai mailbox loop)"
  fi
  if printf '%s\n' "$DMESG_OUTPUT" | grep -Eq 'SR-IOV diagnostic: .*all_ones=1'; then
    fail "Vega20 mmRCC_IOV_FUNC_IDENTIFIER returned 0xffffffff; BAR5 MMIO may be nonresponsive and the VF bit may be a false positive"
  elif printf '%s\n' "$DMESG_OUTPUT" | grep -Eq 'SR-IOV diagnostic: .*VF=1'; then
    fail "Vega20 reports VF=1 in mmRCC_IOV_FUNC_IDENTIFIER; physical MI50 is entering the SR-IOV VF path"
  elif printf '%s\n' "$DMESG_OUTPUT" | grep -Eq 'SR-IOV diagnostic: .*VF=0'; then
    pass "Vega20 SR-IOV diagnostic reports VF=0"
  fi
  printf '%s\n' "$DMESG_OUTPUT" | grep -E 'SR-IOV diagnostic:|MCBP diagnostic:' | tail -n 4 | sed 's/^/  /'
else
  warn "cannot read dmesg (run as root)"
fi

hdr "User-space nodes"
if [ -e "$R/dev/kfd" ]; then pass "/dev/kfd exists"; else fail "/dev/kfd missing (KFD not loaded: ROCm won't work; Vulkan may)"; fi
if compgen -G "$R/dev/dri/renderD*" >/dev/null; then
  pass "render node(s): $(cd "$R/dev/dri" && echo renderD*)"
else
  fail "no /dev/dri/renderD*"
fi
KFD_GFX906_NODE=""
for n in "$R"/sys/class/kfd/kfd/topology/nodes/*; do
  [ -r "$n/properties" ] || continue
  v=$(awk '/^gfx_target_version/{print $2}' "$n/properties")
  if [ "$v" = 90006 ]; then
    KFD_GFX906_NODE=$(basename "$n")
    pass "KFD topology exposes gfx906 GPU node $KFD_GFX906_NODE (gfx_target_version=$v)"
  elif [ -n "$v" ] && [ "$v" != 0 ]; then
    echo "  KFD node $(basename "$n"): gfx_target_version=$v"
  fi
done
if [ -e "$R/dev/kfd" ] && [ -z "$KFD_GFX906_NODE" ]; then
  fail "/dev/kfd exists but KFD topology has no registered gfx906 GPU node"
fi

rocminfo_has_gfx906_gpu() {
  printf '%s\n' "$1" | awk '
    /^[[:space:]]*Agent[[:space:]]+[0-9]+[[:space:]]*$/ {
      if (active && agent_name == "gfx906" && agent_type == "gpu") found = 1
      active = 1
      agent_name = ""
      agent_type = ""
      next
    }
    active && /^[[:space:]]*Name:/ {
      value = $0
      sub(/^[[:space:]]*Name:[[:space:]]*/, "", value)
      agent_name = tolower(value)
      next
    }
    active && /^[[:space:]]*Device Type:/ {
      value = $0
      sub(/^[[:space:]]*Device Type:[[:space:]]*/, "", value)
      agent_type = tolower(value)
    }
    END {
      if (active && agent_name == "gfx906" && agent_type == "gpu") found = 1
      exit !found
    }
  '
}

hdr "User-space tools (optional)"
if command -v vulkaninfo >/dev/null; then
  vulkaninfo --summary 2>/dev/null | grep -E 'deviceName|driverName' | sed 's/^/  /'
else
  echo "  vulkaninfo not installed (apt install vulkan-tools mesa-vulkan-drivers)"
fi
ROCMINFO_FOUND=0
for t in "$R/opt/rocm/bin/rocminfo" rocminfo; do
  if command -v "$t" >/dev/null 2>&1; then
    ROCMINFO_FOUND=1
    echo "  command: $t"
    ROCMINFO_OUTPUT=$(unset HSA_OVERRIDE_GFX_VERSION; HSA_USERPTR_FOR_PAGED_MEM=0 "$t" 2>&1)
    ROCMINFO_STATUS=$?
    echo "  exit status: $ROCMINFO_STATUS"
    if [ "$ROCMINFO_STATUS" -ne 0 ]; then
      fail "rocminfo exited with status $ROCMINFO_STATUS"
      [ -n "$ROCMINFO_OUTPUT" ] && printf '%s\n' "$ROCMINFO_OUTPUT" | sed 's/^/    /'
    elif rocminfo_has_gfx906_gpu "$ROCMINFO_OUTPUT"; then
      pass "rocminfo reports an MI50-compatible gfx906 GPU agent"
      printf '%s\n' "$ROCMINFO_OUTPUT" | grep -iE 'Name:.*gfx906|Marketing Name|Device Type:[[:space:]]*GPU' | sed 's/^/    /'
    else
      fail "rocminfo exited successfully but did not report a gfx906 GPU agent"
      [ -n "$ROCMINFO_OUTPUT" ] && printf '%s\n' "$ROCMINFO_OUTPUT" | sed 's/^/    /'
    fi
    break
  fi
done
if [ "$ROCMINFO_FOUND" -eq 0 ]; then
  echo "  rocminfo not found (install the ROCm userspace stack to verify HIP discovery)"
fi
if [ "$COH" = no ] && [ "${HSA_USERPTR_FOR_PAGED_MEM:-1}" != 0 ]; then
  warn "non-coherent host: export HSA_USERPTR_FOR_PAGED_MEM=0 before running ROCm (scripts/rocm-env.sh)"
fi

echo
echo "Done: $FAILS failure(s). Paste this output when asking for help."
[ "$FAILS" -eq 0 ]
