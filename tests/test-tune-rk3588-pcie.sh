#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/tune-rk3588-pcie.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
root="$tmp/root"
mkdir -p "$root/proc/irq/42" "$root/proc/irq/43" "$root/sys/kernel/mm/ksm" "$root/sys/bus/pci/devices/0000:41:00.0"
printf '0x1002\n' > "$root/sys/bus/pci/devices/0000:41:00.0/vendor"
printf '0x66a1\n' > "$root/sys/bus/pci/devices/0000:41:00.0/device"
mkdir -p "$root/sys/devices/system/cpu"/cpu{0..7}
printf '0-7\n' > "$root/sys/devices/system/cpu/online"
for cpu in 0 1 2 3; do printf '512\n' > "$root/sys/devices/system/cpu/cpu$cpu/cpu_capacity"; done
for cpu in 4 5 6 7; do printf '1024\n' > "$root/sys/devices/system/cpu/cpu$cpu/cpu_capacity"; done
printf ' 42: 0 0 0 0 0 0 0 0 GICv3 42 Level amdgpu\n 43: 0 0 0 0 0 0 0 0 GICv3 43 Level pcie\n' > "$root/proc/interrupts"
printf '0\n' > "$root/proc/irq/42/smp_affinity_list"
printf '0-7\n' > "$root/proc/irq/43/smp_affinity_list"
printf '0\n' > "$root/sys/kernel/mm/ksm/run"

output="$(MI50_TUNE_ROOT="$root" bash "$script" --dry-run)"
grep -q 'Found Vega 20 device at 0000:41:00.0' <<< "$output"
grep -q 'Selected online CPU 7 (capacity 1024' <<< "$output"
grep -q 'set amdgpu IRQ 42 affinity' <<< "$output"
if grep -q 'IRQ 43 affinity' <<< "$output"; then
  echo "ERROR: generic PCIe IRQ was selected." >&2
  exit 1
fi
grep -q 'enable KSM' <<< "$output"
grep -q 'PCIe MPS/MRRS unchanged' <<< "$output"
grep -q 'zram and vm.swappiness unchanged' <<< "$output"
[[ "$(cat "$root/proc/irq/42/smp_affinity_list")" == 0 ]]
[[ "$(cat "$root/proc/irq/43/smp_affinity_list")" == 0-7 ]]
[[ "$(cat "$root/sys/kernel/mm/ksm/run")" == 0 ]]

if MI50_TUNE_ROOT="$root" bash "$script" --apply >"$tmp/rejected.out" 2>&1; then
  echo "ERROR: fixture-root --apply unexpectedly succeeded." >&2
  exit 1
fi
grep -q 'forbidden with MI50_TUNE_ROOT' "$tmp/rejected.out"

# Without a Vega 20 endpoint, even KSM and IRQ tuning must be skipped.
no_gpu="$tmp/no-gpu"
mkdir -p "$no_gpu/sys/kernel/mm/ksm" "$no_gpu/sys/devices/system/cpu/cpu7" "$no_gpu/proc/irq/42"
printf '0\n' > "$no_gpu/sys/kernel/mm/ksm/run"
printf '7\n' > "$no_gpu/sys/devices/system/cpu/online"
printf '1024\n' > "$no_gpu/sys/devices/system/cpu/cpu7/cpu_capacity"
printf ' 42: 0 GICv3 42 Level amdgpu\n' > "$no_gpu/proc/interrupts"
printf '0\n' > "$no_gpu/proc/irq/42/smp_affinity_list"
no_gpu_output="$(MI50_TUNE_ROOT="$no_gpu" bash "$script" --dry-run)"
grep -q 'No supported AMD Vega 20 PCI device found' <<< "$no_gpu_output"
if grep -q 'enable KSM' <<< "$no_gpu_output"; then
  echo "ERROR: KSM was considered without a Vega 20 device." >&2
  exit 1
fi
if grep -q 'set amdgpu IRQ' <<< "$no_gpu_output"; then
  echo "ERROR: IRQ affinity was considered without a Vega 20 device." >&2
  exit 1
fi
[[ "$(cat "$no_gpu/sys/kernel/mm/ksm/run")" == 0 ]]
[[ "$(cat "$no_gpu/proc/irq/42/smp_affinity_list")" == 0 ]]

printf 'PASS: simulated RK3588 CPU topology, amdgpu-only IRQ selection, KSM dry-run, and fixture write guard.\n'
