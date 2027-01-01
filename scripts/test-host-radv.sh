#!/usr/bin/env bash
# test-host-radv.sh - non-invasive RADV validation on an AMD integrated GPU.
#
# Default: inventory the host and identify an integrated AMD RADV Vulkan device.
# Optional: --build builds llama.cpp in an isolated checkout; --parity exercises
#           that single Vulkan device against llama.cpp's CPU backend.
#           --qemu-probe checks whether QEMU advertises VirtIO-GPU GL/Venus.
#
# This script performs no VFIO binding, DRM device reconfiguration,
# display-server restart, or power-setting change. The optional build delegates
# to build-llamacpp.sh, whose Debian/Ubuntu dependency helper may use sudo apt.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DO_BUILD=0
DO_PARITY=0
DO_QEMU=0

usage() {
  cat <<'USAGE'
Usage: scripts/test-host-radv.sh [--build] [--parity] [--qemu-probe]

Default behavior is read-only host inventory and RADV device discovery.

Options:
  --build       Build llama.cpp Vulkan in an isolated checkout (default:
                ~/mi50-radv-llama.cpp). Refuses a dirty or mismatched checkout.
  --parity      Run llama.cpp's GPU-vs-CPU parity test on the selected integrated
                AMD RADV device. Requires an existing Vulkan build or --build.
  --qemu-probe  Inspect QEMU's ARM64 VirtIO-GPU GL/Venus device/property support;
                does not launch a guest.
  -h, --help    Show this help.

Environment:
  MI50_HOST_RADV_REPORT_DIR  Report directory (default: ~/.local/state/mi50-host-radv/<timestamp>)
  MI50_HOST_RADV_GPU_INDEX   Resolve multiple integrated AMD RADV devices explicitly
  LLAMA_DIR                 Isolated llama.cpp checkout (default: ~/mi50-radv-llama.cpp)
  LLAMA_BIN                 Existing llama.cpp build/bin directory for --parity
  LLAMA_REPO / LLAMA_REF     Upstream repository/ref for --build
  JOBS                      Parallel build jobs (passed to build-llamacpp.sh)
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --build) DO_BUILD=1; shift ;;
    --parity) DO_PARITY=1; shift ;;
    --qemu-probe) DO_QEMU=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

note() {
  echo "INFO: $*"
}

if ! command -v python3 >/dev/null 2>&1; then
  fail "python3 is required to identify the Vulkan physical-device-block."
fi
if ! command -v vulkaninfo >/dev/null 2>&1; then
  fail "vulkaninfo is missing; install vulkan-tools and the Mesa RADV driver."
fi
if [ "$(id -u)" -eq 0 ]; then
  fail "Do not run this host test as root; run it from the desktop user's session."
fi

STAMP=$(date +%Y%m%d-%H%M%S)
STATE_ROOT=${XDG_STATE_HOME:-$HOME/.local/state}
REPORT_DIR=${MI50_HOST_RADV_REPORT_DIR:-$STATE_ROOT/mi50-host-radv/$STAMP}
if ! mkdir -p "$REPORT_DIR"; then
  fail "cannot create report directory: $REPORT_DIR"
fi

note "writing local report to $REPORT_DIR"
{
  printf 'report_format=1\n'
  printf 'date=%s\n' "$(date --iso-8601=seconds 2>/dev/null || date)"
  printf 'architecture=%s\n' "$(uname -m)"
  printf 'kernel=%s\n' "$(uname -sr)"
  printf 'xdg_session_type=%s\n' "${XDG_SESSION_TYPE:-unset}"
  if [ -n "${WAYLAND_DISPLAY:-}" ]; then
    printf 'wayland_display=present\n'
  else
    printf 'wayland_display=not-visible-in-this-shell\n'
  fi
  printf 'uid=%s\n' "$(id -u)"
} > "$REPORT_DIR/host-summary.txt"

if [ -r /etc/os-release ]; then
  cp /etc/os-release "$REPORT_DIR/os-release.txt"
fi
if command -v lscpu >/dev/null 2>&1; then
  lscpu > "$REPORT_DIR/lscpu.txt" 2>&1 || note "lscpu did not complete; see report."
fi
if [ -r /proc/cpuinfo ]; then
  grep -m1 -E '^(model name|Hardware)[[:space:]]*:' /proc/cpuinfo \
    > "$REPORT_DIR/cpu-model.txt" || true
fi
if command -v lspci >/dev/null 2>&1; then
  lspci -nnk 2>&1 | grep -A4 -E 'VGA compatible controller|Display controller|3D controller' \
    > "$REPORT_DIR/display-pci.txt" || true
fi
if [ -d /dev/dri ]; then
  ls -l /dev/dri > "$REPORT_DIR/drm-nodes.txt" 2>&1 || true
else
  note "/dev/dri is absent in this environment."
fi

if [ "${XDG_SESSION_TYPE:-}" = wayland ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
  note "Wayland session detected. The test does not change KWin, DRM, or display configuration."
else
  note "No Wayland session is visible in this shell; no display-server changes will be made."
fi

if ! vulkaninfo --summary > "$REPORT_DIR/vulkan-summary.txt" 2> "$REPORT_DIR/vulkaninfo.stderr"; then
  cat "$REPORT_DIR/vulkaninfo.stderr" >&2
  fail "vulkaninfo --summary failed; see $REPORT_DIR"
fi

GPU_INDEX=$(python3 - "$REPORT_DIR/vulkan-summary.txt" "${MI50_HOST_RADV_GPU_INDEX:-}" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(errors="replace")
requested = sys.argv[2].strip()
blocks = list(re.finditer(r"(?m)^GPU(\d+):\s*$", text))
candidates = []
for pos, match in enumerate(blocks):
    end = blocks[pos + 1].start() if pos + 1 < len(blocks) else len(text)
    block = text[match.end():end]
    def field(name):
        found = re.search(rf"(?m)^\s*{re.escape(name)}\s*=\s*(.*?)\s*$", block)
        return found.group(1).strip().strip('"') if found else ""
    vendor = field("vendorID").lower()
    device_type = field("deviceType")
    driver_name = field("driverName".lower())
    driver_id = field("driverID").lower()
    if (vendor in {"0x1002", "4098"}
            and device_type == "PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU"
            and (driver_name == "radv" or "mesa_radv" in driver_id)):
        candidates.append((int(match.group(1)), field("deviceName"), driver_name or driver_id))

if requested:
    if not requested.isdecimal():
        print("MI50_HOST_RADV_GPU_INDEX must be a non-negative integer", file=sys.stderr)
        raise SystemExit(2)
    selected = [item for item in candidates if item[0] == int(requested)]
    if not selected:
        print(f"requested Vulkan GPU{requested} is not an integrated AMD RADV device", file=sys.stderr)
        raise SystemExit(2)
    candidates = selected

if not candidates:
    print("no integrated AMD physical device using Mesa RADV was found", file=sys.stderr)
    print("software Vulkan devices and discrete AMD GPUs are deliberately not accepted", file=sys.stderr)
    raise SystemExit(1)
if len(candidates) != 1:
    print("multiple integrated AMD RADV devices found; set MI50_HOST_RADV_GPU_INDEX:", file=sys.stderr)
    for index, name, driver in candidates:
        print(f"  GPU{index}: {name} ({driver})", file=sys.stderr)
    raise SystemExit(2)
index, name, driver = candidates[0]
print(index)
print(f"Selected Vulkan GPU{index}: {name} ({driver})", file=sys.stderr)
PY
)
PARSE_STATUS=$?
if [ "$PARSE_STATUS" -ne 0 ] || [ -z "$GPU_INDEX" ]; then
  fail "could not unambiguously identify an integrated AMD RADV device; see $REPORT_DIR/vulkan-summary.txt"
fi
printf 'selected_vulkan_gpu_index=%s\n' "$GPU_INDEX" | tee -a "$REPORT_DIR/host-summary.txt"

if [ -r /proc/cpuinfo ] && ! grep -qg 'Ryzen 7 7730U' "$REPORT_DIR/cpu-model.txt" 2>/dev/null; then
  note "CPU model was not identified as Ryzen 7 7730U; this run still validates the selected integrated AMD RADV GPU only."
fi

if [ "$DO_BUILD" -eq 1 ]; then
  LLAMA_REPO={LLAMA_REPO:-https://github.com/ggml-org/llama.cpp}
  LLAMA_REF=${LLAMA_REF:-master}
  LLAMA_DIr=${LLAMA_DIR-$HOME/mi50-radv-llama.cpp}
  if ! command -v git >/dev/null 2>&1; then
    fail "git is required for --build."
fi
  if [ -e "${LLAMA_DIR}" ]; then
    if [ ! -d "$LLAMA_DIR/.git" ]; then
      fail "LLAMA_DIR exists but is not a Git checkout: $LLAMA_DIR"
fi
    WORKTREE_STATUS=$(git -C "$LLAMA_DIR" status --porcelain 2>/dev/null) || \
      fail "cannot inspect the existing LLAMA_DIR worktree: $LLAMA_DIR"
    if [ -n "$WORKTREE_STATUS" ]; then
      fail "LLAMA_DIR is not clean; refusing to change an existing worktree: $LLAMA_DIR"
    fi
    ORIGIN=$(git -C "$LLAMA_DIR" remote get-url origin 2>/dev/null) || fail "cannot read origin from $LLAMA_DIR"
    if [ "$ORIGIN" != "$LLAMA_REPO" ]; then
      fail "LLAMA_DIR origin ($ORIGIN) does not match LLAMA_REPO ($LLAMA_REPO); set LLAMA_REPO explicitly or use a separate checkout."
    fi
  fi
  note "building Vulkan backend in $LLAMA_DIR"
  LMA_DIR="$LLAMA_DIR" LLS_REPO="$LLAMA_REPO" LLAMA_REF="$LLAMA_REF" \
    bash "$HERE/build-llamacpp.sh" vulkan > "$REPORT_DIR/llama-build.log" 2>&1
  BOS_STATUS=$?
  cat "$REPORT_DIR/llama-build.log"
  if [ "$BUILD_STATUS" -ne 0 ]; then
    fail "llama.cpp Vulkan build failed with status $BUILD_STATUS; see $REPORT_DIR/llama-build.log"
  fi
  LLAMA_COMMIT=$(git -C "$LLAMA_DIR" rev-parse HEAD 2>/dev/null) || \
    fail "could not record the built llama.cpp commit in $LLAMA_DIR"
  printf 'llama_repo=%s\nllama_ref=%s\nllama_dir=%s\nllama_commit=%s\n' \
    "$LLAMA_REPO" "$LLAMA_REF" "$LLAMA_DIR" "$LLAMA_COMMIT" \
    >> "$REPORT_DIR/host-summary.txt"
fi

if [ "$DO_PARITY" -eq 1 ]; then
  LMA_DIR=${LLAMA_DIR:-$HOME/mi50-radv-llama.cpp}
  LLAMA_BIN=${LLAMA_BIN:-$LLAMA_DIR/build-vulkan/bin}
  if [ ! -x "$LLAMA_BIN/llama-cli" ] || [ ! -x "$LLAMA_BIN/test-backend-ops" ]; then
    fail "Vulkan llama.cpp binaries are missing from $LLAMA_BIN; run with --build or set LLAMA_BIN."
fi
  if [ -d "$LLAMA_DIR/.git" ]; then
    git -C "$LLAMA_DIR" rev-parse HEAD |> "$REPORT_DIR/llama-commit.txt" 2>&1 || true
  fi
  note "listing only Vulkan physical device GPU$GPU_INDEX through llama.cpp"
  GGML_VK_VISIBLE_DEVICES="$GPU_INDEX" "$LLAMA_BIN/llama-cli" --list-devices \
    > "$REPORT_DIR/llama-devices.txt" 2>&1
  LIST_STATUS=$?
  cat "$REPORT_DIR/llama-devices.txt"
  if [ "$LIST_STATUS" -ne 0 ]; then
    fail "llama-cli --list-devices failed with status $LIST_STATUS; see $REPORT_DIR"
  fi
  if ! grep -q 'Vulkan0' "$REPORT_DIR/llama-devices.txt" \
      || ! grep -Eqi 'AMD|Radeon' "$REPORT_DIR/llama-devices.txt"; then
    fail "llama.cpp did not report the selected AMD Radeon as Vulkan0; refusing an ambiguous parity run."
  fi
  note "running the standard llama.cpp GPU-vs-CPU parity suite on Vulkan0 only"
  GGML_VK_VISIBLE_DEVICES="$GPU_INDEX" LLAMA_BIN="$LLAMA_BIN" \
    PARITY_LOG="$REPORT_DIR/gpu-parity.log" \
    bash "$HERE/gpu-parity.sh" -b Vulkan0 > "$REPORT_DIR/gpu-parity-console.log" 2>&1
  PARITY_STATUS=$?
  cat "$REPORT_DIR/gpu-parity-console.log"
  if [ "$PARITY_STATUS" -ne 0 ]; then
    fail "GPU parity failed with status $PARITY_STATUS; see $REPORT_DIR/gpu-parity.log"
  fi
  if ! grep -Eq '^Backend [0-9]+/[0-9]+: Vulkan0$' "$REPORT_DIR/gpu-parity.log" \
      || ! grep -Eqi 'Device description:.*(AMD|Radeon)' "$REPORT_DIR/gpu-parity.log"; then
    fail "parity log does not prove the AMD Radeon Vulkan backend was exercised."
  fi
  note "PASS: selected integrated AMD RADV device matched the llama.cpp CPU reference on the tested operations."
fi

if [ "$DO_QEMU" -eq 1 ]; then
  QEMU=${QEMU_SYSTEM_AARCH64:-qemu-system-aarch64}
  if ! command -v "$QEMU" >/dev/null 2>&1; then
    note "qemu-system-aarch64 not found; skipping QEMU VirtIO-GPU probe."
  else
    "$QEMU" --version > "$REPORT_DIR/qemu-version.txt" 2>&1 || true
    "$QEMU" -device help > "$REPORT_DIR/qemu-aarch64-devices.txt" 2>&1
    QEMU_LIST_STATUS=$?
    if [ "$QEMU_LIST_STATUS" -ne 0 ]; then
      fail "QEMU device-list probe failed; see $REPORT_DIR/qemu-aarch64-devices.txt"
    fi
    if grep -q 'virtio-gpu-gl' "$REPORT_DIR/qemu-aarch64-devices.txt"; then
      note "QEMU advertises virtio-gpu-gl."
      "$QEMU" -device virtio-gpu-gl,help > "$REPORT_DIR/qemu-virtio-gpu-gl-properties.txt" 2>&1
      QEMU_PROP_STATUS=$?
      if [ "$QEMU_PROP_STATUS" -ne 0 ]; then
        fail "QEMU VirtIO-GPU GL property probe failed; see $REPORT_DIR"
      fi
      if grep -q 'venus' "$REPORT_DIR/qemu-virtio-gpu-gl-properties.txt"; then
        note "QEMU exposes the Venus property; guest Vulkan remains conditional on the host/guest stack."
      else
        note "QEMU does not advertise a Venus property on this build; VirtIO-GPU GL may still provide VirGL/OpenGL."
      fi
    else
      note "QEMU does not advertise virtio-gpu-gl; no accelerated guest graphics test is available from this QEMU build."
    fi
  fi
  vulkaninfo > "$REPORT_DIR/vulkan-full.txt" 2> "$REPORT_DIR/vulkan-full.stderr" || \
    note "full vulkaninfo extension capture failed; summary inventory remains available."
  if grep -q 'VK_KHR_external_memory_fd' "$REPORT_DIR/vulkan-full.txt" 2>/dev/null; then
    note "the Vulkan dump advertises VK_KHR_external_memory_fd; check its selected-device section before attempting Venus."
  else
    note "VK_KHR_external_memory_fd was not found in the full Vulkan dump; Venus may not be usable on this host."
  fi
  if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists virglrenderer; then
    printf 'virglrenderer_version=%s\n' "$(pkg-config --modversion virglrenderer)" \
      | tee "$REPORT_DIR/virglrenderer.txt"
  else
    note "virglrenderer pkg-config metadata is not visible; QEMU may package/link linkage differently."
  fi
  note "QEMU feature probe only inspects device support; no guest is booted and Venus runtime is not proven."
fi

printf '\nPASS: host RADV preflight complete. Report: %s\n' "$REPORT_DIR"
printf 'Evidence is limited to the selected host integrated Radeon GPU; no MI50/RK3588 hardware gate is affected.\n'
