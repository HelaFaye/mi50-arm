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
UPSTREAM=0004:40:00.0
T_PASS=0; T_FAIL=0

# --- mocks -------------------------------------------------------------------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/lspci" <<'M'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK/lspci-calls"
[ -f "$MOCK/nogpu" ] && { [[ " $* " == *" -D "* ]] && echo "0000:00:00.0 PCI bridge [0604]: Rockchip RK3588 [1d87:3588]"; exit 0; }
case " $* " in
  *" -s $GPU -vvv "*)      cat "$MOCK/lspci-device-vvv";;
  *" -s $GPU -vv "*)       cat "$MOCK/lspci-endpoint-vv";;
  *" -s $UPSTREAM -vv "*)  cat "$MOCK/lspci-root-vv";;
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
  local bridge=$plat/pci0004:40/0004:40:00.0
  local dev=$bridge/$GPU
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
  ln -s "$bridge" "$r/sys/bus/pci/devices/$UPSTREAM"
  echo 0x060400 > "$bridge/class"
  echo 0x038000 > "$dev/class"
  echo 0x1002 > "$dev/vendor"
  echo 0x66a1 > "$dev/device"
  if [[ $opts == *" bigbar "* || $opts == *" bigbar-noflags "* ]]; then
    if [[ $opts == *" bigbar-noflags "* ]]; then
      printf '0x0000000000000000 0x00000003ffffffff 0x0000000000000000\n' > "$dev/resource"
    else
      printf '0x0000000000000000 0x00000007ffffffff 0x000000000014220c\n' > "$dev/resource"
    fi
    echo 0000000000003f00 > "$dev/resource0_resize"
  else
    printf '0x0000000900000000 0x000000090fffffff 0x000000000014220c\n' > "$dev/resource"
  fi
  printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n' >> "$dev/resource"
  if [[ $opts == *" bigbar-noflags "* ]]; then
    printf '0x0000000000000000 0x0000000000000000 0x0000000000000000\n' >> "$dev/resource"
  else
    printf '0x0000000910000000 0x00000009101fffff 0x000000000014220c\n' >> "$dev/resource"
  fi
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
  if [[ $opts == *" gen3x2 "* ]]; then
    echo "LnkSta: Speed 8GT/s, Width x2 (downgraded)" > "$r/mock/lspci-root-vv"
  else
    echo "LnkSta: Speed 8GT/s, Width x4" > "$r/mock/lspci-root-vv"
  fi
  cat > "$r/mock/lspci-endpoint-vv" <<'P'
LnkCap: Port #0, Speed 16GT/s, Width x16
LnkSta: Speed 16GT/s, Width x16
P
  if [[ $opts == *" bigbar "* || $opts == *" bigbar-noflags "* ]]; then
    if [[ $opts == *" bigbar-noflags "* ]]; then
      BAR0_SIZE=16G
    else
      BAR0_SIZE=32G
    fi
    cat > "$r/mock/lspci-device-vvv" <<P
Control: I/O- Mem+ BusMaster-
Region 0: Memory at <unassigned> (64-bit, prefetchable) [size=$BAR0_SIZE]
Region 2: Memory at <unassigned> (64-bit, prefetchable) [size=2M]
Region 5: Memory at f0200000 (32-bit, non-prefetchable) [size=512K]
LnkCap: Port #0, Speed 16GT/s, Width x16
LnkSta: Speed 16GT/s, Width x16
P
  elif [[ $opts == *" mem-disabled "* ]]; then
    cat > "$r/mock/lspci-device-vvv" <<'P'
Control: I/O- Mem- BusMaster-
Region 0: Memory at 0x0000000900000000 (64-bit, prefetchable) [size=256M]
Region 2: Memory at 0x0000000910000000 (64-bit, prefetchable) [size=2M]
Region 5: Memory at f0200000 (32-bit, non-prefetchable) [size=512K]
LnkCap: Port #0, Speed 16GT/s, Width x16
LnkSta: Speed 16GT/s, Width x16
P
  else
    cat > "$r/mock/lspci-device-vvv" <<'P'
Control: I/O- Mem+ BusMaster+
Region 0: Memory at 0x0000000900000000 (64-bit, prefetchable) [size=256M]
Region 2: Memory at 0x0000000910000000 (64-bit, prefetchable) [size=2M]
Region 5: Memory at f0200000 (32-bit, non-prefetchable) [size=512K]
LnkCap: Port #0, Speed 16GT/s, Width x16
LnkSta: Speed 16GT/s, Width x16
P
  fi
  if [[ $opts == *" ringfail "* ]]; then
    echo "[    5.1] amdgpu 0004:41:00.0: [drm:amdgpu_ring_test_helper [amdgpu]] *ERROR* ring gfx test failed (-110)" > "$r/mock/dmesg"
  elif [[ $opts == *" mailbox-all-ones "* ]]; then
    cat > "$r/mock/dmesg" <<'D'
[    5.1] amdgpu 0004:41:00.0: SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]=0xffffffff all_ones=1 VF=1 IOV=1 PCI_COMMAND_status=0 PCI_COMMAND=0x0002 Mem=1 BusMaster=0 BAR0={start=0x0,end=0x3ffffffff,flags=0x0} BAR2={start=0x0,end=0x0,flags=0x0} BAR5={start=0xf0200000,end=0xf027ffff,flags=0x40200}
[    5.2] amdgpu 0004:41:00.0: MCBP diagnostic: parameter=-1 detected_vf=1 enabled=1
D
  elif [[ $opts == *" mailbox "* ]]; then
    cat > "$r/mock/dmesg" <<'D'
[    5.1] amdgpu 0004:41:00.0: SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]=0x00000001 all_ones=0 VF=1 IOV=0 PCI_COMMAND_status=0 PCI_COMMAND=0x0002 Mem=1 BusMaster=0 BAR0={start=0x900000000,end=0x90fffffff,flags=0x14220c} BAR2={start=0x910000000,end=0x9101fffff,flags=0x14220c} BAR5={start=0xf0200000,end=0xf027ffff,flags=0x40200}
[    5.2] amdgpu 0004:41:00.0: MCBP diagnostic: parameter=-1 detected_vf=1 enabled=1
[    5.3] amdgpu 0004:41:00.0: trn=2 ACK should not assert! wait again !
D
  else
    {
      echo "[    5.1] [drm] Initialized amdgpu 3.59.0 for 0004:41:00.0"
      if [[ $opts == *" bigbar-noflags "* ]]; then
        echo "[    5.2] pci 0004:41:00.0: BAR 0: no space for [mem size 0x400000000 64bit pref]"
        echo "[    5.3] pci 0004:41:00.0: BAR 0: failed to assign [mem size 0x400000000 64bit pref]"
        echo "[    5.4] pci 0004:41:00.0: BAR 2: failed to assign [mem size 0x00200000 64bit pref]"
      fi
    } > "$r/mock/dmesg"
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
  OUT=$(env -u HSA_USERPTR_FOR_PAGED_MEM PATH="$WORK/bin:/usr/bin:/bin" MOCK="$1/mock" HSA_OVERRIDE_GFX_VERSION=10.3.0 GPU=$GPU UPSTREAM=$UPSTREAM \
        CHECK_ROOT="$1" CHECK_ARCH=aarch64 CHECK_KREL=6.12.0-test bash "$CHECK" 2>&1); RC=$?
}

mkroot "$WORK/healthy"; check "$WORK/healthy"
run "healthy non-coherent RK3588" 0 '\\[PASS\\] found .*1002:66a1' 'PASS\\] upstream link is Gen3 x4' \\
    'PCI command: Control: I/O- Mem\\+ BusMaster+' \\
    'BAR0 raw resource:' 'BAR2 raw resource:' 'BAR5 raw resource:' \\
    'Endpoint capability: LnkCap: Port #0, Speed 16GT/s, Width x16' \\
    'BAR0: 0x0000000900000000  256 MiB' 'BAR5: .*512 KiB' 'NOT DMA-coherent' 'PASS\\] amdgpu is bound' \\
    'AMDGPU initialization completion marker found' 'KFD topology exposes gfx906 GPU node' \\
    'CONFIG_HSA_AMD=y' 'gfx_target_version=90006' 'HSA_USERPTR_FOR_PAGED_MEM=0' \\
    'PCI sysfs path .*sys/bus/pci/devices/0004:41:00.0 reports vendor=0x1002 device=0x66a1' \\
    'PASS\\] /dev/kfd exists' 'render node\\(s\\): renderD128' \\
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
run "upstream Gen3 x2 link is reported as degraded, not passed" 0 \\
    'WARN\\] upstream Gen3 link width is x2; expected x4' \\
    'Endpoint capability: LnkCap: Port #0, Speed 16GT/s, Width x16'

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

mkroot "$WORK/bigbar-noflags" bigbar-noflags; check "$WORK/bigbar-noflags"
run "BAR assignment failures are detected when sysfs flags are zero" 1 \\
    'BAR0 allocation failure reported by the kernel' \\
    'BAR2 allocation failure reported by the kernel'

mkroot "$WORK/mailbox" mailbox; check "$WORK/mailbox"
run "Vega20 VF classification and stuck mailbox are hard failures" 1 \\
    'VF=1 in mmRCC_IOV_FUNC_IDENTIFIER' \\
    'AMDGPU SR-IOV mailbox acknowledgement remains asserted' \\
    'AMDGPU initialization completion marker is absent'

mkroot "$WORK/kfd-no-gpu"; rm -f "$WORK/kfd-no-gpu/sys/class/kfd/kfd/topology/nodes/1/properties"; check "$WORK/kfd-no-gpu"
run "/dev/kfd without gfx906 topology is rejected" 1 \\
    '/dev/kfd exists but KFD topology has no registered gfx906 GPU node'

mkroot "$WORK/mailbox-all-ones" mailbox-all-ones; check "$WORK/mailbox-all-ones"
run "all-ones VF register read is diagnosed as a possible BAR5 MMIO failure" 1 \
    'mmRCC_IOV_FUNC_IDENTIFIER returned 0xffffffff' \
    'VF bit may be a false positive'

mkroot "$WORK/mem-disabled" mem-disabled; check "$WORK/mem-disabled"
run "PCI memory decoding disabled is a hard failure" 1 \
    'PCI memory decoding is disabled'

mkroot "$WORK/bigbar100" bigbar vbios=113-D1631711-100; check "$WORK/bigbar100"
run "fixed-BAR VBIOS cannot fit" 1 'FAIL\] VBIOS 113-D1631711-100 has no Resizable BAR' '113-D1631700-111'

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
