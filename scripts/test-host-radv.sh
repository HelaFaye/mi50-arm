#!/usr/bin/env bash
# Non-invasive RADV host validation for an AMD integrated GPU.
# Default: inventory; --build: isolated llama.cpp build; --parity: selected-GPU parity;
# --qemu-probe: inspect QEMU VirtIO-GPU GL/Venus capabilities without booting a guest.
# Never binds VFIO, reconfigures DRM, restarts KWin, or changes GPU power settings.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=0
PARITY=0
QEMU_PROBE=0

usage() {
  cat <<'USAGE'
Usage: scripts/test-host-radv.sh [--build] [--parity] [--qemu-probe]
  Default       Read-only host inventory and integrated AMD RADV discovery.
  --build       Build llama.cpp Vulkan in ~/mi50-radv-llama.cpp (isolated checkout).
  --parity      Run GPU-vs-CPU parity on the selected integrated RADV device.
  --qemu-probe  Inspect QEMU VirtIO-GPU GL/Venus support; does not launch a guest.
  -h, --help    Show this help.

Environment:
  MI50_HOST_RADV_REPORT_DIR  Report directory (default: ~/.local/state/mi50-host-radv/<timestamp>)
  MI50_HOST_RADV_GPU_INDEX   Explicit Vulkan index if multiple integrated AMD RADV GPUs exist
  LLAMA_DIR                  Isolated llama.cpp checkout (default: ~/mi50-radv-llama.cpp)
  LLAMA_BIN                  Existing llama.cpp build/bin directory for --parity
  LLAMA_REPO / LLAMA_REF     Upstream repo/ref for --build
  JOBS                       Parallel build jobs for --build
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --build) BUILD=1; shift ;;
    --parity) PARITY=1; shift ;;
    --qemu-probe) QEMU_PROBE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

fail() { echo "FAIL: $*" >&2; exit 1; }
note() { echo "INFO: $*"; }

command -v python3 >/dev/null 2>&1 || fail "python3 is required."
command -v vulkaninfo >/dev/null 2>&1 || fail "vulkaninfo is missing; install vulkan-tools and Mesa RADV."
[ "$(id -u)" -ne 0 ] || fail "Do not run as root; run from the desktop user's session."

STAMP=$(date +%Y%m%d-%H%M%S)
STATE_ROOT=${XDG_STATE_HOME:-$HOME/.local/state}
REPORT_DIR=${MI50_HOST_RADV_REPORT_DIR:-$STATE_ROOT/mi50-host-radv/$STAMP}
mkdir -p "$REPORT_DIR" || fail "cannot create report directory: $REPORT_DIR"
note "writing report to $REPORT_DIR"

{
  printf 'report_format=1\n'
  printf 'date=%s\n' "$(date --iso-8601=seconds 2>/dev/null || date)"
  printf 'architecture=%s\n' "$(uname -m)"
  printf 'kernel=%s\n' "$(uname -sr)"
  printf 'xdg_session_type=%s\n' "${XDG_SESSION_TYPE:-unset}"
  printf 'wayland_display=%s\n' "${WAYLAND_DISPLAY:+present}"
  printf 'uid=%s\n' "$(id -u)"
} > "$REPORT_DIR/host-summary.txt"
if [ -r /etc/os-release ]; then cp /etc/os-release "$REPORT_DIR/os-release.txt"; fi
if command -v lscpu >/dev/null 2>&1; then lscpu > "$REPORT_DIR/lscpu.txt" 2>&1 || true; fi
if [ -r /proc/cpuinfo ]; then
  grep -m1 -E '^(model name|Hardware)[[:space:]]*:' /proc/cpuinfo > "$REPORT_DIR/cpu-model.txt" || true
fi
if command -v lspci >/dev/null 2>&1; then
  lspci -nnk 2>&1 | grep -A4 -E 'VGA compatible controller|Display controller|3D controller' > "$REPORT_DIR/display-pci.txt" || true
fi
if [ -d /dev/dri ]; then ls -l /dev/dri > "$REPORT_DIR/drm-nodes.txt" 2>&1 || true; fi

if [ "${XDG_SESSION_TYPE:-}" = wayland ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
  note "Wayland session detected; this script does not change KWin, DRM, display, or power configuration."
else
  note "No Wayland session is visible in this shell; no display-server changes will be made."
fi

if ! vulkaninfo --summary > "$REPORT_DIR/vulkan-summary.txt" 2> "$REPORT_DIR/vulkaninfo.stderr"; then
  cat "$REPORT_DIR/vulkaninfo.stderr" >&2
  fail "vulkaninfo --summary failed; see $REPORT_DIR"
fi

if ! python3 - "$REPORT_DIR/vulkan-summary.txt" "${MI50_HOST_RADV_GPU_INDEX:-}" > "$REPORT_DIR/selected-gpu-index.txt" 2> "$REPORT_DIR/device-selection.stderr" <<'PY'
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
    driver_name = field("driverName").lower()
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
then
  cat "$REPORT_DIR/device-selection.stderr" >&2
  fail "could not identify exactly one integrated AMD RADV device; see $REPORT_DIR/vulkan-summary.txt"
fi
GPU_INDEX=$(cat "$REPORT_DIR/selected-gpu-index.txt")
printf 'selected_vulkan_gpu_index=%s\n' "$GPU_INDEX" | tee -a "$REPORT_DIR/host-summary.txt"
cat "$REPORT_DIR/device-selection.stderr"

if [ -r "$REPORT_DIR/cpu-model.txt" ] && ! grep -qi 'Ryzen 7 7730U' "$REPORT_DIR/cpu-model.txt"; then
  note "CPU model was not identified as Ryzen 7 7730U; this run validates the selected integrated AMD RADV GPU only."
fi

if [ "$BUILD" -eq 1 ]; then
  LLAMA_REPO=${LLAMA_REPO:-https://github.com/ggml-org/llama.cpp}
  LLAMA_REF=${LLAMA_REF:-master}
  LLAMA_DIR=${LLAMA_DIR:-$HOME/mi50-radv-llama.cpp}
  command -v git >/dev/null 2>&1 || fail "git is required for --build."
  if [ -e "$LLAMA_DIR" ]; then
    [ -d "$LLAMA_DIR/.git" ] || fail "LLAMA_DIR exists but is not a Git checkout: $LLAMA_DIR"
    WORKTREE_STATUS=$(git -C "$LLAMA_DIR" status --porcelain 2>/dev/null) || fail "cannot inspect $LLAMA_DIR"
    [ -z "$WORKTREE_STATUS" ] || fail "LLAMA_DIR is dirty; refusing to modify it: $LLAMA_DIR"
    ORIGIN=$(git -C "$LLAMA_DIR" remote get-url origin 2>/dev/null) || fail "cannot read origin from $LLAMA_DIR"
    [ "$ORIGIN" = "$LLAMA_REPO" ] || fail "LLAMA_DIR origin does not match LLAMA_REPO; use a separate checkout."
  fi
  note "building Vulkan backend in isolated checkout $LLAMA_DIR"
  LLAMA_DIR="$LLAMA_DIR" LLAMA_REPO="$LLAMA_REPO" LLAMA_REF="$LLAMA_REF" \
    bash "$HERE/build-llamacpp.sh" vulkan > "$REPORT_DIR/llama-build.log" 2>&1
  BUILD_STATUS=$?
  cat "$REPORT_DIR/llama-build.log"
  [ "$BUILD_STATUS" -eq 0 ] || fail "llama.cpp Vulkan build failed ($BUILD_STATUS); see $REPORT_DIR/llama-build.log"
  LLAMA_COMMIT=$(git -C "$LLAMA_DIR" rev-parse HEAD 2>/dev/null) || fail "cannot record llama.cpp commit"
  printf 'llama_repo=%s\nllama_ref=%s\nllama_dir=%s\nllama_commit=%s\n' \
    "$LLAMA_REPO" "$LLAMA_REF" "$LLAMA_DIR" "$LLAMA_COMMIT" >> "$REPORT_DIR/host-summary.txt"
fi

if [ "$PARITY" -eq 1 ]; then
  LLAMA_DIR=${LLAMA_DIR:-$HOME/mi50-radv-llama.cpp}
  LLAMA_BIN=${LLAMA_BIN:-$LLAMA_DIR/build-vulkan/bin}
  if ! { [ -x "$LLAMA_BIN/llama-cli" ] && [ -x "$LLAMA_BIN/test-backend-ops" ]; }; then
    fail "Vulkan llama.cpp binaries are missing from $LLAMA_BIN; run --build or set LLAMA_BIN."
  fi
  if [ -d "$LLAMA_DIR/.git" ]; then git -C "$LLAMA_DIR" rev-parse HEAD > "$REPORT_DIR/llama-commit.txt" 2>&1 || true; fi

  note "listing only Vulkan physical device GPU$GPU_INDEX through llama.cpp"
  GGML_VK_VISIBLE_DEVICES="$GPU_INDEX" "$LLAMA_BIN/llama-cli" --list-devices > "$REPORT_DIR/llama-devices.txt" 2>&1
  LIST_STATUS=$?
  cat "$REPORT_DIR/llama-devices.txt"
  [ "$LIST_STATUS" -eq 0 ] || fail "llama-cli --list-devices failed ($LIST_STATUS); see $REPORT_DIR"
  if ! { grep -q 'Vulkan0' "$REPORT_DIR/llama-devices.txt" &&
         grep -Eqi 'AMD|Radeon' "$REPORT_DIR/llama-devices.txt"; }; then
    fail "llama.cpp did not report the selected AMD Radeon as Vulkan0; refusing ambiguous parity."
  fi
  if grep -Eq 'Vulkan[1-9][0-9]*' "$REPORT_DIR/llama-devices.txt"; then
    fail "llama.cpp exposed additional Vulkan devices after GGML_VK_VISIBLE_DEVICES selection; refusing a potentially unfiltered parity run."
  fi

  note "running llama.cpp GPU-vs-CPU parity on Vulkan0 only"
  GGML_VK_VISIBLE_DEVICES="$GPU_INDEX" LLAMA_BIN="$LLAMA_BIN" PARITY_LOG="$REPORT_DIR/gpu-parity.log" \
    bash "$HERE/gpu-parity.sh" -b Vulkan0 > "$REPORT_DIR/gpu-parity-console.log" 2>&1
  PARITY_STATUS=$?
  cat "$REPORT_DIR/gpu-parity-console.log"
  [ "$PARITY_STATUS" -eq 0 ] || fail "GPU parity failed ($PARITY_STATUS); see $REPORT_DIR/gpu-parity.log"
  if ! { grep -Eq '^Backend [0-9]+/[0-9]+: Vulkan0
  note "PASS: selected integrated AMD RADV device matched llama.cpp CPU reference on tested operations."
fi

if [ "$QEMU_PROBE" -eq 1 ]; then
  QEMU=${QEMU_SYSTEM_AARCH64:-qemu-system-aarch64}
  if ! command -v "$QEMU" >/dev/null 2>&1; then
    note "qemu-system-aarch64 not found; skipping QEMU VirtIO-GPU probe."
  else
    "$QEMU" --version > "$REPORT_DIR/qemu-version.txt" 2>&1 || true
    "$QEMU" -device help > "$REPORT_DIR/qemu-aarch64-devices.txt" 2>&1
    QEMU_STATUS=$?
    [ "$QEMU_STATUS" -eq 0 ] || fail "QEMU device-list probe failed; see $REPORT_DIR/qemu-aarch64-devices.txt"
    if grep -q 'virtio-gpu-gl' "$REPORT_DIR/qemu-aarch64-devices.txt"; then
      "$QEMU" -device virtio-gpu-gl,help > "$REPORT_DIR/qemu-virtio-gpu-gl-properties.txt" 2>&1
      QEMU_STATUS=$?
      [ "$QEMU_STATUS" -eq 0 ] || fail "QEMU VirtIO-GPU property probe failed; see $REPORT_DIR"
      if grep -q 'venus' "$REPORT_DIR/qemu-virtio-gpu-gl-properties.txt"; then
        note "QEMU exposes the Venus property; guest Vulkan still depends on host/guest compatibility."
      else
        note "QEMU does not expose Venus on this build; VirGL/OpenGL may still be available."
      fi
    else
      note "QEMU does not advertise virtio-gpu-gl; no accelerated guest graphics path is available from this build."
    fi
  fi
  vulkaninfo > "$REPORT_DIR/vulkan-full.txt" 2> "$REPORT_DIR/vulkan-full.stderr" || note "full Vulkan extension capture failed."
  if grep -q 'VK_KHR_external_memory_fd' "$REPORT_DIR/vulkan-full.txt" 2>/dev/null; then
    note "VK_KHR_external_memory_fd appears in the Vulkan dump; inspect selected-device support before Venus testing."
  else
    note "VK_KHR_external_memory_fd was not found; Venus may not be usable on this host."
  fi
  if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists virglrenderer; then
    printf 'virglrenderer_version=%s\n' "$(pkg-config --modversion virglrenderer)" | tee "$REPORT_DIR/virglrenderer.txt"
  else
    note "virglrenderer pkg-config metadata is not visible; QEMU may package/link it differently."
  fi
  note "QEMU probe is discovery only: it does not launch a guest, and Venus runtime compatibility is not proven."
fi

printf '\nPASS: host RADV preflight complete. Report: %s\n' "$REPORT_DIR"
printf 'Evidence is limited to the selected host integrated Radeon GPU; no MI50/RK3588 hardware gate is affected.\n'
 "$REPORT_DIR/gpu-parity.log" &&
         grep -Eqi 'Device description:.*(AMD|Radeon)' "$REPORT_DIR/gpu-parity.log"; }; then
    fail "parity log does not prove the AMD Radeon Vulkan backend was exercised."
  fi
  note "PASS: selected integrated AMD RADV device matched llama.cpp CPU reference on tested operations."
fi

if [ "$QEMU_PROBE" -eq 1 ]; then
  QEMU=${QEMU_SYSTEM_AARCH64:-qemu-system-aarch64}
  if ! command -v "$QEMU" >/dev/null 2>&1; then
    note "qemu-system-aarch64 not found; skipping QEMU VirtIO-GPU probe."
  else
    "$QEMU" --version > "$REPORT_DIR/qemu-version.txt" 2>&1 || true
    "$QEMU" -device help > "$REPORT_DIR/qemu-aarch64-devices.txt" 2>&1
    QEMU_STATUS=$?
    [ "$QEMU_STATUS" -eq 0 ] || fail "QEMU device-list probe failed; see $REPORT_DIR/qemu-aarch64-devices.txt"
    if grep -q 'virtio-gpu-gl' "$REPORT_DIR/qemu-aarch64-devices.txt"; then
      "$QEMU" -device virtio-gpu-gl,help > "$REPORT_DIR/qemu-virtio-gpu-gl-properties.txt" 2>&1
      QEMU_STATUS=$?
      [ "$QEMU_STATUS" -eq 0 ] || fail "QEMU VirtIO-GPU property probe failed; see $REPORT_DIR"
      if grep -q 'venus' "$REPORT_DIR/qemu-virtio-gpu-gl-properties.txt"; then
        note "QEMU exposes the Venus property; guest Vulkan still depends on host/guest compatibility."
      else
        note "QEMU does not expose Venus on this build; VirGL/OpenGL may still be available."
      fi
    else
      note "QEMU does not advertise virtio-gpu-gl; no accelerated guest graphics path is available from this build."
    fi
  fi
  vulkaninfo > "$REPORT_DIR/vulkan-full.txt" 2> "$REPORT_DIR/vulkan-full.stderr" || note "full Vulkan extension capture failed."
  grep -q 'VK_KHR_external_memory_fd' "$REPORT_DIR/vulkan-full.txt" 2>/dev/null && \
    note "VK_KHR_external_memory_fd appears in the Vulkan dump; inspect selected-device support before Venus testing." || \
    note "VK_KHR_external_memory_fd was not found; Venus may not be usable on this host."
  if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists virglrenderer; then
    printf 'virglrenderer_version=%s\n' "$(pkg-config --modversion virglrenderer)" | tee "$REPORT_DIR/virglrenderer.txt"
  else
    note "virglrenderer pkg-config metadata is not visible; QEMU may package/link it differently."
  fi
  note "QEMU probe is discovery only: it does not launch a guest, and Venus runtime compatibility is not proven."
fi

printf '\nPASS: host RADV preflight complete. Report: %s\n' "$REPORT_DIR"
printf 'Evidence is limited to the selected host integrated Radeon GPU; no MI50/RK3588 hardware gate is affected.\n'
