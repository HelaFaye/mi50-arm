#!/usr/bin/env bash
# Mock-based regression tests for scripts/test-host-radv.sh.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=$HERE/../scripts/test-host-radv.sh
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAIL=0

fail_case() {
  echo "FAIL: $*" >&2
  FAIL=$((FAIL + 1))
}
pass_case() {
  echo "PASS: $*"
  PASS=$((PASS + 1))
}

mkdir -p "$WORK/bin"
cat > "$WORK/bin/id" <<'MOCK'
#!/bin/sh
if [ "${MOCK_ROOT:-0}" = 1 ]; then echo 0; else echo 1000; fi
MOCK
cat > "$WORK/bin/vulkaninfo" <<'MOCK'
#!/bin/sh
cat "$VULKAN_FIXTURE"
exit "${VULKAN_STATUS:-0}"
MOCK
cat > "$WORK/bin/lspci" <<'MOCK'
#!/bin/sh
printf '04:00.0 VGA compatible controller [0300]: Advanced Micro Devices, Inc. [AMD/ATI] Barcelo [1002:15e7]\n\tKernel driver in use: amdgpu\n'
MOCK
cat > "$WORK/bin/lscpu" <<'MOCK'
#!/bin/sh
printf 'Architecture: x86_64\nModel name: AMD Ryzen 7 7730U with Radeon Graphics\n'
MOCK
cat > "$WORK/bin/qemu-system-aarch64" <<'MOCK'
#!/bin/sh
case "$*" in
  *"-device help"*) printf 'name "virtio-gpu-gl"\nname "virtio-gpu-pci"\n' ;;
  *"virtio-gpu-gl,help"*) printf 'hostmem= size\nblob= bool\nvenus= bool\n' ;;
  *) echo "unexpected QEMU invocation: $*" >&2; exit 7 ;;
esac
MOCK
chmod +x "$WORK/bin"/*

cat > "$WORK/radv.txt" <<'FIXTURE'
Devices:
========
GPU0:
    vendorID = 0x1002
    deviceID = 0x1638
    deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
    deviceName = AMD Radeon Graphics (RADV RENOIR)
    driverID = DRIVER_ID_MESA_RADV
    driverName = radv
GPU1:
    vendorID = 0x1002
    deviceID = 0x744c
    deviceType = PHYSICAL_DEVICE_TYPE_DISCRETE_GPU
    deviceName = AMD Radeon RX 7900 XTX
    driverID = DRIVER_ID_MESA_RADV
    driverName = radv
FIXTURE
cat > "$WORK/amdvlk.txt" <<'FIXTURE'
Devices:
========
GPU0:
    vendorID = 0x1002
    deviceID = 0x1638
    deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
    deviceName = AMD Radeon Graphics
    driverID = DRIVER_ID_AMD_PROPRIETARY
    driverName = amdvlk
FIXTURE
cat > "$WORK/discrete.txt" <<'FIXTURE'
Devices:
========
GPU0:
    vendorID = 0x1002
    deviceID = 0x744c
    deviceType = PHYSICAL_DEVICE_TYPE_DISCRETE_GPU
    deviceName = AMD Radeon RX 7900 XTX (RADV NAVI31)
    driverID = DRIVER_ID_MESA_RADV
    driverName = radv
FIXTURE
cat > "$WORK/multiple.txt" <<'FIXTURE'
Devices:
========
GPU0:
    vendorID = 0x1002
    deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
    deviceName = AMD Radeon Graphics (RADV RENOIR)
    driverID = DRIVER_ID_MESA_RADV
    driverName = radv
GPU1:
    vendorID = 0x1002
    deviceType = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
    deviceName = AMD Radeon Graphics (RADV PHOENIX)
    driverID = DRIVER_ID_MESA_RADV
    driverName = radv
FIXTURE

BASE_ENV=(PATH="$WORK/bin:$PATH" HOME="$WORK/home" XDG_SESSION_TYPE=wayland WAYLAND_DISPLAY=wayland-0)
mkdir -p "$WORK/home"

run_script() {
  local name=$1 expected=$2 fixture=$3 report=$4
  shift 4
  local env_args=() script_args=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    env_args+=("$1")
    shift
  done
  if [ "${1:-}" = "--" ]; then shift; fi
  script_args=("$@")
  if env "${BASE_ENV[@]}" VULKAN_FIXTURE="$fixture" MI50_HOST_RADV_REPORT_DIR="$report" \
      "${env_args[@]}" bash "$SCRIPT" "${script_args[@]}" > "$WORK/output.txt" 2>&1; then
    status=0
  else
    status=$?
  fi
  if [ "$status" -ne "$expected" ]; then
    fail_case "$name (exit $status, expected $expected)"
    cat "$WORK/output.txt"
    return 1
  fi
  return 0
}

# The happy path selects the integrated device and records Wayland without changing it.
if run_script "integrated RADV detected" 0 "$WORK/radv.txt" "$WORK/report-pass"; then
  if grep -q 'selected_vulkan_gpu_index=0' "$WORK/report-pass/host-summary.txt" \
      && grep -q 'xdg_session_type=wayland' "$WORK/report-pass/host-summary.txt" \
      && grep -q 'Wayland session detected' "$WORK/output.txt"; then
    pass_case "integrated RADV detected; Wayland session recorded"
  else
    fail_case "integrated RADV report or Wayland preservation note missing"
    cat "$WORK/output.txt"
  fi
fi

if run_script "wrong Vulkan driver rejected" 1 "$WORK/amdvlk.txt" "$WORK/report-amdvlk"; then
  if grep -q 'no integrated AMD physical device using Mesa RADV' "$WORK/output.txt"; then
    pass_case "non-RADV AMD Vulkan driver rejected"
  else
    fail_case "non-RADV AMD Vulkan rejection message missing"
  fi
fi

if run_script "discrete-only RADV rejected" 1 "$WORK/discrete.txt" "$WORK/report-discrete"; then
  if grep -q 'software Vulkan devices and discrete AMD GPUs are deliberately not accepted' "$WORK/output.txt"; then
    pass_case "discrete-only device set rejected"
  else
    fail_case "discrete-only rejection message missing"
  fi
fi

if run_script "ambiguous integrated RADV rejected" 1 "$WORK/multiple.txt" "$WORK/report-ambiguous"; then
  if grep -q 'multiple integrated AMD RADV devices found' "$WORK/output.txt"; then
    pass_case "ambiguous integrated devices require explicit selection"
  else
    fail_case "ambiguity rejection message missing"
  fi
fi

if run_script "explicit integrated RADV selection" 0 "$WORK/multiple.txt" "$WORK/report-selected" \
    MI50_HOST_RADV_GPU_INDEX=1; then
  if grep -q 'selected_vulkan_gpu_index=1' "$WORK/report-selected/host-summary.txt"; then
    pass_case "explicit integrated RADV index accepted"
  else
    fail_case "selected GPU index was not recorded"
  fi
fi

if run_script "root execution rejected" 1 "$WORK/radv.txt" "$WORK/report-root" MOCK_ROOT=1; then
  if grep -q 'Do not run this host test as root' "$WORK/output.txt"; then
    pass_case "root execution is refused"
  else
    fail_case "root refusal message missing"
  fi
fi

# Exercise llama.cpp selection and the existing parity harness with a mock build.
mkdir -p "$WORK/llama-bin"
cat > "$WORK/llama-bin/llama-cli" <<'MOCK'
#!/bin/sh
[ "${1:-}" = --list-devices ] || exit 8
printf 'Available devices:\n  Vulkan0: AMD Radeon Graphics (RADV RENOIR)\n'
if [ "${EXTRA_VULKAN_DEVICE:-0}" = 1 ]; then
  printf '  Vulkan1: AMD Radeon RX 7900 XTX (RADV NAVI31)\n'
fi
printf 'visible_devices=%s\n' "${GGML_VK_VISIBLE_DEVICES:-unset}"
MOCK
cat > "$WORK/llama-bin/test-backend-ops" <<'MOCK'
#!/bin/sh
printf 'visible_devices=%s\n' "${GGML_VK_VISIBLE_DEVICES:-unset}" > "$BACKEND_ENV_CAPTURE"
cat <<'OUTPUT'
Backend 1/2: Vulkan0
  Device description: AMD Radeon Graphics (RADV RENOIR)
  MUL_MAT(type_a=q4_0,type_b=f32,m=16,n=1,k=256): OK
  18/18 tests passed
  Backend Vulkan0: OK
Backend 2/2: CPU
  Skipping CPU backend
2/2 backends passed
OK
OUTPUT
MOCK
chmod +x "$WORK/llama-bin/llama-cli" "$WORK/llama-bin/test-backend-ops"
if run_script "selected-device parity run" 0 "$WORK/radv.txt" "$WORK/report-parity" \
    LLAMA_BIN="$WORK/llama-bin" BACKEND_ENV_CAPTURE="$WORK/backend-env" -- --parity; then
  if grep -q 'visible_devices=0' "$WORK/backend-env" \
      && grep -q 'Every GPU backend matched the CPU' "$WORK/report-parity/gpu-parity-console.log" \
      && grep -q 'Device description: AMD Radeon Graphics' "$WORK/report-parity/gpu-parity.log"; then
    pass_case "parity selects only the integrated Radeon Vulkan index"
  else
    fail_case "parity selection/report did not identify the Radeon device"
    cat "$WORK/output.txt"
  fi
fi

if run_script "extra Vulkan device after selection rejected" 1 "$WORK/radv.txt" "$WORK/report-unfiltered" \
    LLAMA_BIN="$WORK/llama-bin" EXTRA_VULKAN_DEVICE=1 -- --parity; then
  if grep -q 'additional Vulkan devices after GGML_VK_VISIBLE_DEVICES selection' "$WORK/output.txt"; then
    pass_case "unfiltered llama.cpp Vulkan device list is rejected"
  else
    fail_case "unfiltered device-list rejection message missing"
  fi
fi

if run_script "QEMU VirtIO probe" 0 "$WORK/radv.txt" "$WORK/report-qemu" -- --qemu-probe; then
  if grep -q 'virtio-gpu-gl' "$WORK/report-qemu/qemu-aarch64-devices.txt" \
      && grep -q 'venus' "$WORK/report-qemu/qemu-virtio-gpu-gl-properties.txt" \
      && grep -q 'does not launch a guest' "$WORK/output.txt"; then
    pass_case "QEMU VirtIO-GPU GL/Venus capability probe is non-launching"
  else
    fail_case "QEMU capability probe did not capture expected properties"
    cat "$WORK/output.txt"
  fi
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
