#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2129,SC2001
# Exercises scripts/check-mi50.sh against fake sysfs/devicetree trees and mock
# lspci/dmesg, covering the main failure modes. No hardware needed.
#   ./tests/test-check-mi50.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
CHECK=$HERE/../scripts/check-mi50.sh
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
GPU=0004:41:00.0
T_PASS=0; T_FAIL=0

# --- mocks -------------------------------------------------------------------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/lspci" <<'M'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK/lspci-calls"
[ -f "$MOCK/nogpu" ] && { [[ " $* " == *" -D "* ]] && echo "0000:00:00.0 PCI bridge [0604]: Rockchip RK3588 [1d87:3588]"; exit 0; }
case " $* " in
  *" -vv "*)
    s=$(sed -n 's/.*-s \([^ ]*\).*/\1/p' <<<" $* ")
    if [ -n "$s" ] && [ -f "$MOCK/lspci-vv-$s" ]; then cat "$MOCK/lspci-vv-$s"; else cat "$MOCK/lspci-vv"; fi;;
  *" -D "*)  echo "$GPU Display controller [0380]: Advanced Micro Devices, Inc. [AMD/ATI] Vega 20 [Radeon Pro VII/Radeon Instinct MI50] [1002:66a1] (rev 01)";;
  *" -s "*)  echo "$GPU Display controller [0380]: Advanced Micro Devices, Inc. [AMD/ATI] Vega 20 [Radeon Pro VII/Radeon Instinct MI50] [1002:66a1] (rev 01)";;
esac
M
printf '#!/bin/sh\ncat "$MOCK/dmesg"\n' > "$WORK/bin/dmesg"
cat > "$WORK/bin/rocminfo" <<'M'
#!/usr/bin/env bash
printf '%s' "${HSA_USERPTR_FOR_PAGED_MEM:-unset}" > "$MOCK/rocminfo-env"
printf '%s' "${HSA_OVERRIDE_GFX_VERSION-unset}" > "$MOCK/rocminfo-override"
cat "$MOCK/rocminfo-output"
exit "$(cat "$MOCK/rocminfo-status")"
M
chmod +x "$WORK/bin/"*

# --- fake root builder -------------------------------------------------------
# mkroot <dir> [bigbar] [vfio] [coherent] [ringfail] [vbios=PART-NUMBER]
mkroot() {
  local r=$1; shift; local opts=" $* "
  local dt=$r/sys/firmware/devicetree/base
  local plat=$r/sys/devices/platform/a40000000.pcie
  local dev=$plat/pci0004:40/0004:40:00.0/$GPU
  mkdir -p "$dt/pcie@fe150000" "$dev" "$r/sys/bus/pci/devices" "$r/proc/device-tree" \
           "$r/boot" "$r/lib/firmware/amdgpu" "$r/dev/dri" "$r/sys/class/kfd/kfd/topology/nodes/1" \
           "$r/sys/bus/pci/drivers/amdgpu" "$r/sys/bus/pci/drivers/vfio-pci" "$r/mock"
  printf 'Xunlong Orange Pi 5 Plus\0' > "$r/proc/device-tree/model"
  echo rockchip,rk3588-pcie > "$dt/pcie@fe150000/compatible"
  [[ $opts == *" coherent "* ]] && : > "$dt/pcie@fe150000/dma-coherent"
  ln -s "$dt/pcie@fe150000" "$plat/of_node"
  if [[ $opts == *" mislocated "* ]]; then
    ln -s "$dev" "$r/sys/bus/pci/devices/0000:41:00.0"
  else
    ln -s "$dev" "$r/sys/bus/pci/devices/$GPU"
  fi
  echo 0x1002 > "$dev/vendor"
  echo 0x66a1 > "$dev/device"
  if [[ $opts == *" bigbar "* ]]; then
    printf '0x0000000000000000 0x00000007ffffffff 0x000000000014220c\n' > "$dev/resource"
    [[ $opts == *" norebar "* ]] || echo 0000000000003f00 > "$dev/resource0_resize"
  else
    printf '0x0000000900000000 0x000000090fffffff 0x000000000014220c\n' > "$dev/resource"
  fi
  printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n' >> "$dev/resource"
  printf '0x0000000910000000 0x00000009101fffff 0x000000000014220c\n' >> "$dev/resource"
  printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n' >> "$dev/resource"
  printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n' >> "$dev/resource"
  printf '0x00000000f0200000 0x00000000f027ffff 0x0000000000040200\n' >> "$dev/resource"
  for _ in 1 2 3 4 5 6 7; do printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n' >> "$dev/resource"; done
  if [[ $opts == *" vfio "* ]]; then ln -s "$r/sys/bus/pci/drivers/vfio-pci" "$dev/driver"
  else
    ln -s "$r/sys/bus/pci/drivers/amdgpu" "$dev/driver"
    : > "$r/dev/kfd"; : > "$r/dev/dri/renderD128"
    printf 'cpu_cores_count 0\ngfx_target_version 90006\n' > "$r/sys/class/kfd/kfd/topology/nodes/1/properties"
  fi
  local vb; vb=$(sed -n 's/.* vbios=\([^ ]*\) .*/\1/p' <<<"$opts")
  [ -n "$vb" ] && echo "$vb" > "$dev/vbios_version"
  printf 'CONFIG_DRM_AMDGPU=m\nCONFIG_HSA_AMD=y\nCONFIG_DRM_AMDGPU_USERPTR=y\n' > "$r/boot/config-6.12.0-test"
  : > "$r/lib/firmware/amdgpu/vega20_gpu_info.bin"
  if [[ $opts == *" gen3x2 " ]]; then
    echo "		LnkSta:	Speed 8GT/s, Width x2 (downgraded)" > "$r/mock/lspci-vv"
  else
  echo "		LnkSta:	Speed 8GT/s, Width x4 (downgraded)" > "$r/mock/lspci-vv"
  fi
  if [[ $opts == *" ringfail "* ]]; then
    echo "[    5.1] amdgpu 0004:41:00.0: [drm:amdgpu_ring_test_helper [amdgpu]] *ERROR* ring gfx test failed (-110)" > "$r/mock/dmesg"
  else
    echo "[    5.1] [drm] Initialized amdgpu 3.59.0 for 0004:41:00.0" > "$r/mock/dmesg"
  fi
  cat > "$r/mock/rocminfo-output" <<'R'
*******
Agent 1
*******
  Name:                    AMD Ryzen
  Device Type:             CPU
*******
Agent 2
*******
  Name:                    gfx906
  Marketing Name:          AMD Instinct MI50
  Device Type:             GPU
R
  echo 0 > "$r/mock/rocminfo-status"
  if [[ $opts == *" rocminfofail "* ]]; then
    echo 1 > "$r/mock/rocminfo-status"
    printf 'ROCk module is NOT loaded, possibly no GPU devices\n' > "$r/mock/rocminfo-output"
  elif [[ $opts == *" rocminfonogpu "* ]]; then
    printf '*******\nAgent 1\n*******\n  Name: AMD Ryzen\n  Device Type: CPU\n' > "$r/mock/rocminfo-output"
  elif [[ $opts == *" rocminfoseparated "* ]]; then
    cat > "$r/mock/rocminfo-output" <<'R'
*******
Agent 1
*******
  Name:                    gfx906
  Device Type:             CPU
*******
Agent 2
*******
  Name:                    gfx1100
  Device Type:             GPU
R
  elif [[ $opts == *" vfio "* ]]; then
    echo 1 > "$r/mock/rocminfo-status"
    printf 'Unable to open /dev/kfd read-write: Permission denied\n' > "$r/mock/rocminfo-output"
  fi
}

# expect <name> <expected-exit> <grep-pattern...>  (reads $OUT, $RC)
run() {
  local name=$1 want=$2; shift 2
  local ok=1
  [ "$RC" -eq "$want" ] || { echo "    exit $RC, wanted $want"; ok=0; }
  for pat in "$@"; do
    grep -qE -- "$pat" <<<"$OUT" || { echo "    missing: $pat"; ok=0; }
  done
  if [ $ok -eq 1 ]; then echo "ok   - $name"; T_PASS=$((T_PASS+1))
  else echo "FAIL - $name"; echo "$OUT" | sed 's/^/      | /'; T_FAIL=$((T_FAIL+1)); fi
}
check() { # check <root> -> sets OUT, RC
  OUT=$(env -u HSA_USERPTR_FOR_PAGED_MEM PATH="$WORK/bin:/usr/bin:/bin" MOCK="$1/mock" HSA_OVERRIDE_GFX_VERSION=10.3.0 GPU=$GPU \
        CHECK_ROOT="$1" CHECK_ARCH=aarch64 CHECK_KREL=6.12.0-test bash "$CHECK" 2>&1); RC=$?
}

mkroot "$WORK/healthy"; check "$WORK/healthy"
run "healthy non-coherent RK3588" 0 '\[PASS\] found .*1002:66a1' 'PASS\] link is Gen3' \
    'BAR0: 0x0000000900000000  256 MiB' 'BAR5: .*512 KiB' 'NOT DMA-coherent' 'PASS\] amdgpu is bound' \
    'CONFIG_HSA_AMD=y' 'gfx_target_version=90006' 'HSA_USERPTR_FOR_PAGED_MEM=0' \
    'PCI sysfs path .*sys/bus/pci/devices/0004:41:00.0 reports vendor=0x1002 device=0x66a1' \
    'PASS\] /dev/kfd exists' 'render node\(s\): renderD128' 'KFD node 1: gfx_target_version=90006' \
    'rocminfo reports an MI50-compatible gfx906 GPU agent' 'exit status: 0' 'Done: 0 failure'
if grep -Fqx -- '-D -nn -d 1002:' "$WORK/healthy/mock/lspci-calls"; then
  echo "ok   - PCI inventory queries lspci for AMD vendor 1002"
  T_PASS=$((T_PASS+1))
else
  echo "FAIL - PCI inventory did not query lspci for AMD vendor 1002"
  T_FAIL=$((T_FAIL+1))
fi
if [ "$(cat "$WORK/healthy/mock/rocminfo-env")" = 0 ]; then
  echo "ok   - rocminfo probe uses the non-coherent host setting"; T_PASS=$((T_PASS+1))
else
  echo "FAIL - rocminfo probe omits HSA_USERPTR_FOR_PAGED_MEM=0"; T_FAIL=$((T_FAIL+1))
fi
if [ "$(cat "$WORK/healthy/mock/rocminfo-override")" = unset ]; then
  echo "ok   - rocminfo probe ignores HSA_OVERRIDE_GFX_VERSION for physical inventory"; T_PASS=$((T_PASS+1))
else
  echo "FAIL - rocminfo probe retains HSA_OVERRIDE_GFX_VERSION"; T_FAIL=$((T_FAIL+1))
fi

mkroot "$WORK/gen3x2" gen3x2; check "$WORK/gen3x2"
run "Gen3 x2 link is reported as degraded, not passed" 0 \
    'WARN\] Gen3 link width is x2; expected x4'

mkroot "$WORK/mislocated" mislocated; check "$WORK/mislocated"
run "PCI sysfs BDF must match the domain-qualified lspci address" 1 \
    'FAIL\] PCI sysfs device path missing: .*sys/bus/pci/devices/0004:41:00.0'

mkroot "$WORK/wrongvendor"; echo 0x1234 > "$WORK/wrongvendor/sys/bus/pci/devices/$GPU/vendor"; check "$WORK/wrongvendor"
run "PCI sysfs vendor must match AMD vendor 0x1002" 1 \
    'FAIL\] PCI sysfs vendor mismatch .*expected 0x1002, found 0x1234'

mkroot "$WORK/rocminfofail" rocminfofail; check "$WORK/rocminfofail"
run "rocminfo nonzero exit and KFD diagnostic are preserved" 1 \
    'exit status: 1' 'FAIL\] rocminfo exited with status 1' 'ROCk module is NOT loaded'

mkroot "$WORK/rocminfonogpu" rocminfonogpu; check "$WORK/rocminfonogpu"
run "rocminfo success without a gfx906 GPU agent is rejected" 1 \
    'exit status: 0' 'FAIL\] rocminfo exited successfully but did not report a gfx906 GPU agent' 'Device Type: CPU'

mkroot "$WORK/rocminfoseparated" rocminfoseparated; check "$WORK/rocminfoseparated"
run "rocminfo does not combine gfx906 CPU and unrelated GPU agents" 1 \
    'exit status: 0' 'FAIL\] rocminfo exited successfully but did not report a gfx906 GPU agent'
mkroot "$WORK/bigbar" bigbar; check "$WORK/bigbar"
run "32 GiB BAR0 unassigned" 1 'FAIL\] BAR0 \(32 GiB\) is NOT assigned' 'resource0_resize exists' 'echo 8 >'

mkroot "$WORK/bigbar100" bigbar vbios=113-D1631711-100; check "$WORK/bigbar100"
run "fixed-BAR VBIOS cannot fit" 1 'FAIL\] VBIOS 113-D1631711-100 has no Resizable BAR' '113-D1631700-111'

# The hardware report: 16 GiB-class BAR0 unassigned, no Resizable BAR, amdgpu
# bound but never initialised (no vbios_version).
mkroot "$WORK/norebar" bigbar norebar; check "$WORK/norebar"
run "no Resizable BAR and unassigned BAR0 is a VBIOS problem" 1 \
    'FAIL\] the card has no Resizable BAR capability and BAR0 is unassigned' \
    'amdgpu is bound but did not finish initialising the card'
if grep -q 'amdgpu not bound' <<<"$OUT"; then
  echo "FAIL - VBIOS line claims amdgpu is not bound while it is"; T_FAIL=$((T_FAIL+1))
else
  echo "ok   - VBIOS line reports the bound-but-uninitialised driver"; T_PASS=$((T_PASS+1))
fi

# The card's own switch reports 16GT/s x16; the root port is what trained.
mkroot "$WORK/cardgen4"
echo "		LnkSta:	Speed 16GT/s, Width x16" > "$WORK/cardgen4/mock/lspci-vv-$GPU"
echo "		LnkSta:	Speed 8GT/s, Width x4" > "$WORK/cardgen4/mock/lspci-vv-0004:40:00.0"
check "$WORK/cardgen4"
run "link is judged at the root port, not the card-internal switch" 0 \
    'root port 0004:40:00.0 LnkSta:' 'PASS\] link is Gen3 x4' 'card-internal link \(GPU function\) LnkSta:	Speed 16GT/s'
if grep -q 'Gen4 link exceeds' <<<"$OUT"; then
  echo "FAIL - card-internal Gen4 link still raises the Gen4 warning"; T_FAIL=$((T_FAIL+1))
else
  echo "ok   - card-internal Gen4 link does not raise the Gen4 warning"; T_PASS=$((T_PASS+1))
fi

mkroot "$WORK/v420" vbios=113-D1640200-043; check "$WORK/v420"
run "Resizable BAR VBIOS" 0 'PASS\] VBIOS 113-D1640200-043 supports Resizable BAR' 'Done: 0 failure'

mkroot "$WORK/vbunk" vbios=113-D9999999-001; check "$WORK/vbunk"
run "unknown VBIOS" 0 'VBIOS 113-D9999999-001: not in the table'

mkroot "$WORK/vfio" vfio; check "$WORK/vfio"
run "vfio-pci bound (blueprint config)" 1 'FAIL\] vfio-pci is bound' 'FAIL\] /dev/kfd missing'

mkroot "$WORK/coh" coherent; check "$WORK/coh"
run "coherent host bridge" 0 'PASS\] PCIe host bridge is DMA-coherent'

mkroot "$WORK/ring" ringfail; check "$WORK/ring"
run "ring test failure in dmesg" 1 'FAIL\] ring/IB test failures'

mkroot "$WORK/nogpu"; : > "$WORK/nogpu/mock/nogpu"; check "$WORK/nogpu"
run "no GPU on bus" 2 'FAIL\] no Vega 20 device'

echo; echo "$T_PASS passed, $T_FAIL failed"
[ "$T_FAIL" -eq 0 ]
