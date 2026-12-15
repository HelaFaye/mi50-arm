#!/usr/bin/env bash
# Build a minimal native-ARM64 TheRock 10.3.0 core for gfx906.
# This is experimental and must remain separate from the production ROCm prefix.
set -Eeuo pipefail

fail() { printf '[therock-mi50] ERROR: %s\n' "$*" >&2; exit 1; }
log()  { printf '\n[therock-mi50] %s\n' "$*"; }

REPO_URL=https://github.com/ROCm/TheRock.git
PIN_FILE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/experiments/therock/lock.json"
BUILDER_ROOT=${THEROCK_BUILDER_ROOT:-/mnt/therock-mi50-arm64}
BUILD_JOBS=${THEROCK_BUILD_JOBS:-2}
FETCH_JOBS=${THEROCK_FETCH_JOBS:-4}

[ -f "$PIN_FILE" ] || fail "TheRock pin file not found: $PIN_FILE"
ROCK_REF=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["commit"])' "$PIN_FILE")
ROCK_VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$PIN_FILE")
ROCK_TARGET=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["gpu_target"])' "$PIN_FILE")
[ "$ROCK_TARGET" = gfx906 ] || fail "This experiment is restricted to gfx906, got $ROCK_TARGET"

for value in "$BUILD_JOBS" "$FETCH_JOBS"; do
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || fail "Parallelism must be a positive integer: $value"
done

case "$(uname -m)" in
  aarch64|arm64) ;;
  *) fail "Native AArch64 build required; host architecture is $(uname -m)" ;;
esac

# The first upstream build proof uses the documented Ubuntu 24.04 environment.
# shellcheck disable=SC1091
source /etc/os-release
[ "${ID:-}" = ubuntu ] || fail "Expected Ubuntu 24.04; found ${ID:-unknown}"
[ "${VERSION_ID:-}" = 24.04 ] || fail "Expected Ubuntu 24.04; found ${VERSION_ID:-unknown}"

[ -d "$BUILDER_ROOT" ] || fail "Builder storage directory does not exist: $BUILDER_ROOT"
[ -w "$BUILDER_ROOT" ] || fail "Builder storage is not writable: $BUILDER_ROOT"
MOUNT_INFO=$(findmnt -T "$BUILDER_ROOT" -n -o TARGET,FSTYPE,OPTIONS) \
  || fail "Cannot determine filesystem for $BUILDER_ROOT"
read -r MOUNT_TARGET MOUNT_FSTYPE MOUNT_OPTIONS <<<"$MOUNT_INFO"
[ "$MOUNT_TARGET" != / ] || fail "Use a dedicated persistent filesystem, not the system root filesystem"
case ",$MOUNT_OPTIONS," in *,rw,*) ;; *) fail "Builder filesystem is not mounted read-write: $MOUNT_OPTIONS" ;; esac

FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail "Cannot determine free space on $BUILDER_ROOT"
MIN_FREE_KB=$((240 * 1024 * 1024))
if (( FREE_KB < MIN_FREE_KB )); then
  fail "Need at least 240 GiB free on $BUILDER_ROOT; found $((FREE_KB / 1024 / 1024)) GiB"
fi

for cmd in git cmake ninja python3 pkg-config gcc g++ gfortran readelf findmnt df awk sed tee sha256sum; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing builder prerequisite: $cmd"
done
command -v patchelf >/dev/null 2>&1 || fail "Install TheRock's pinned patched patchelf before building"
python3 -c 'import tomllib' >/dev/null 2>&1 || fail "Python 3.11+ with tomllib is required"

SOURCE="$BUILDER_ROOT/source"
OUTPUT="$BUILDER_ROOT/output"
BUILD="$OUTPUT/build-$ROCK_REF-gfx906-minimal"
CONFIG_MARKER="$BUILD/.mi50-therock-build-config"
CONFIG_SIGNATURE="$ROCK_REF|gfx906|minimal-core-v1"
VENV="$BUILDER_ROOT/venv"
REPORTS="$BUILDER_ROOT/reports"
mkdir -p "$BUILDER_ROOT" "$OUTPUT" "$REPORTS"

# Never reuse an unmarked CMake build tree: old enabled components could leave
# stale artifacts that look like outputs of this minimal configuration.
if [ -d "$BUILD" ]; then
  if [ -f "$CONFIG_MARKER" ]; then
    [ "$(cat "$CONFIG_MARKER")" = "$CONFIG_SIGNATURE" ] || fail "Existing build tree has a different config signature: $BUILD"
  elif [ -n "$(find "$BUILD" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
    fail "Refusing to reuse an unmarked non-empty build tree: $BUILD; inspect and move it aside"
  fi
fi
mkdir -p "$BUILD"

if [ ! -e "$SOURCE" ]; then
  log "Cloning pinned TheRock source into $SOURCE"
  git clone --filter=blob:none --no-checkout "$REPO_URL" "$SOURCE"
elif [ ! -d "$SOURCE/.git" ]; then
  fail "Refusing to use non-Git source path: $SOURCE"
fi

if [ -n "$(git -C "$SOURCE" status --porcelain --untracked-files=all)" ]; then
  fail "Tracked or untracked working-tree changes exist in $SOURCE; inspect the checkout before retrying"
fi
git -C "$SOURCE" fetch --depth 1 origin "$ROCK_REF"
git -C "$SOURCE" checkout --detach FETCH_HEAD
ACTUAL_REF=$(git -C "$SOURCE" rev-parse HEAD)
[ "$ACTUAL_REF" = "$ROCK_REF" ] || fail "TheRock checkout mismatch: $ACTUAL_REF != $ROCK_REF"

log "TheRock $ROCK_VERSION pinned at $ACTUAL_REF"
log "Builder mount: $MOUNT_TARGET ($MOUNT_FSTYPE); free: $((FREE_KB / 1024 / 1024)) GiB"
log "Build parallelism: $BUILD_JOBS; source-fetch parallelism: $FETCH_JOBS"

if [ ! -x "$VENV/bin/python" ]; then
  python3 -m venv "$VENV"
fi
"$VENV/bin/python" -m pip install --upgrade pip
"$VENV/bin/python" -m pip install -r "$SOURCE/requirements.txt"

log 'Fetching only TheRock compiler-runtime source stage (without optional DVC payloads).'
"$VENV/bin/python" "$SOURCE/build_tools/fetch_sources.py" \
  --stage compiler-runtime \
  --depth 1 \
  --jobs "$FETCH_JOBS" \
  --dvc-projects=""

log 'Configuring the minimal gfx906 compiler and HIP runtime feature set.'
CMAKE_ARGS=(
  -GNinja
  -DCMAKE_BUILD_TYPE=Release
  -DTHEROCK_AMDGPU_FAMILIES=gfx906
  -DTHEROCK_ENABLE_ALL=OFF
  -DTHEROCK_ENABLE_CORE=OFF
  -DTHEROCK_ENABLE_COMM_LIBS=OFF
  -DTHEROCK_ENABLE_CV_LIBS=OFF
  -DTHEROCK_ENABLE_STORAGE_LIBS=OFF
  -DTHEROCK_ENABLE_DEBUG_TOOLS=OFF
  -DTHEROCK_ENABLE_MATH_LIBS=OFF
  -DTHEROCK_ENABLE_ML_LIBS=OFF
  -DTHEROCK_ENABLE_PROFILER=OFF
  -DTHEROCK_ENABLE_DC_TOOLS=OFF
  -DTHEROCK_ENABLE_MEDIA_LIBS=OFF
  -DTHEROCK_ENABLE_EMULATION=OFF
  -DTHEROCK_ENABLE_COMPILER=ON
  -DTHEROCK_ENABLE_CORE_RUNTIME=ON
  -DTHEROCK_ENABLE_KPACK=ON
  -DTHEROCK_ENABLE_HIP_RUNTIME=ON
  -DTHEROCK_ENABLE_CORE_AMDSMI=OFF
  -DTHEROCK_ENABLE_CORE_RUNTIME_TESTS=OFF
  -DTHEROCK_ENABLE_CORE_KFDTESTS=OFF
  -DTHEROCK_ENABLE_OCL_ICD=OFF
  -DTHEROCK_ENABLE_OCL_RUNTIME=OFF
  -DTHEROCK_BUILD_TESTING=OFF
  -DTHEROCK_BUNDLE_SYSDEPS=ON
)
cmake -S "$SOURCE" -B "$BUILD" "${CMAKE_ARGS[@]}" 2>&1 | tee "$REPORTS/configure.log"
cp -f "$BUILD/CMakeCache.txt" "$REPORTS/CMakeCache.txt"

log 'Verifying the resolved CMake feature selection before compiling.'
python3 - "$BUILD/CMakeCache.txt" "$REPORTS/feature-selection.json" <<'PY_FEATURES'
import json
import re
import sys
from pathlib import Path

cache_path = Path(sys.argv[1])
report_path = Path(sys.argv[2])
values = {}
for line in cache_path.read_text(encoding="utf-8", errors="replace").splitlines():
    match = re.match(r"^([^:#]+):BOOL=(ON|OFF)$", line)
    if match:
        values[match.group(1)] = match.group(2)

expected_on = {
    "THEROCK_ENABLE_COMPILER",
    "THEROCK_ENABLE_CORE_RUNTIME",
    "THEROCK_ENABLE_KPACK",
    "THEROCK_ENABLE_HIP_RUNTIME",
}
expected_off = {
    "THEROCK_ENABLE_ALL",
    "THEROCK_ENABLE_CORE",
    "THEROCK_ENABLE_COMM_LIBS",
    "THEROCK_ENABLE_CV_LIBS",
    "THEROCK_ENABLE_STORAGE_LIBS",
    "THEROCK_ENABLE_DEBUG_TOOLS",
    "THEROCK_ENABLE_MATH_LIBS",
    "THEROCK_ENABLE_ML_LIBS",
    "THEROCK_ENABLE_PROFILER",
    "THEROCK_ENABLE_DC_TOOLS",
    "THEROCK_ENABLE_MEDIA_LIBS",
    "THEROCK_ENABLE_EMULATION",
    "THEROCK_ENABLE_CORE_AMDSMI",
    "THEROCK_ENABLE_CORE_RUNTIME_TESTS",
    "THEROCK_ENABLE_CORE_KFDTESTS",
    "THEROCK_ENABLE_OCL_ICD",
    "THEROCK_ENABLE_OCL_RUNTIME",
}
errors = []
for key in sorted(expected_on):
    actual = values.get(key)
    if actual != "ON":
        errors.append(f"{key}: expected ON, got {actual!r}")
for key in sorted(expected_off):
    actual = values.get(key)
    if actual != "OFF":
        errors.append(f"{key}: expected OFF, got {actual!r}")
if errors:
    raise SystemExit("Unsafe TheRock feature selection:\n  " + "\n  ".join(errors))

selected = {key: values[key] for key in sorted(expected_on | expected_off)}
report_path.write_text(json.dumps(selected, indent=2) + "\n")
print(f"Verified {len(selected)} explicit TheRock feature settings")
PY_FEATURES
printf '%s\n' "$CONFIG_SIGNATURE" > "$CONFIG_MARKER"

log 'Building only the configured TheRock artifacts and flattened distribution.'
cmake --build "$BUILD" --target therock-artifacts therock-dist \
  --parallel "$BUILD_JOBS" 2>&1 | tee "$REPORTS/build.log"

[ -d "$BUILD/artifacts" ] || fail "TheRock did not create $BUILD/artifacts"
[ -d "$BUILD/dist" ] || fail "TheRock did not create $BUILD/dist"
ARTIFACT_COUNT=$(find "$BUILD/artifacts" -name artifact_manifest.txt -type f | wc -l)
(( ARTIFACT_COUNT > 0 )) || fail 'No TheRock artifact manifests were generated'

ROCINFO=$(find -L "$BUILD/dist" -type f -name rocminfo -print -quit)
[ -n "$ROCINFO" ] || fail 'Built distribution does not contain rocminfo'
grep -q 'Machine:.*AArch64' < <(readelf -h "$ROCINFO") \
  || fail "rocminfo is not an AArch64 executable: $ROCINFO"

HIPCC=$(find -L "$BUILD/dist" -type f -name hipcc -print -quit)
[ -n "$HIPCC" ] || fail 'Built distribution does not contain hipcc'
CLANG=$(find -L "$BUILD/dist" -type f -name clang -print -quit)
[ -n "$CLANG" ] || fail 'Built distribution does not contain the AMD LLVM clang executable'
grep -q 'Machine:.*AArch64' < <(readelf -h "$CLANG") \
  || fail "TheRock clang executable is not AArch64: $CLANG"

log 'Generating pinned source/submodule provenance manifest.'
"$VENV/bin/python" "$SOURCE/build_tools/generate_therock_manifest.py" \
  --output "$REPORTS/therock_manifest.json" \
  --commit HEAD
git -C "$SOURCE" submodule status --recursive > "$REPORTS/submodules.txt"
sha256sum "$REPORTS/therock_manifest.json" "$REPORTS/CMakeCache.txt" \
  > "$REPORTS/report-files.sha256"

export SOURCE BUILD REPORTS ROCK_REF ROCK_VERSION ROCK_TARGET ARTIFACT_COUNT ROCINFO HIPCC CLANG
python3 - <<'PY'
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform

build = Path(os.environ["BUILD"])
reports = Path(os.environ["REPORTS"])
os_release = {}
for line in Path("/etc/os-release").read_text().splitlines():
    if "=" in line:
        key, value = line.split("=", 1)
        os_release[key] = value.strip('"')

manifest = {
    "schema": 1,
    "created_utc": datetime.now(timezone.utc).isoformat(),
    "therock_repository": "https://github.com/ROCm/TheRock.git",
    "therock_commit": os.environ["ROCK_REF"],
    "rocm_version": os.environ["ROCK_VERSION"],
    "host_architecture": platform.machine(),
    "host_os": os_release.get("PRETTY_NAME", ""),
    "gpu_target": os.environ["ROCK_TARGET"],
    "enabled_artifact_count": int(os.environ["ARTIFACT_COUNT"]),
  "feature_selection_report": str(reports / "feature-selection.json"),
    "build_directory": str(build),
    "artifacts_directory": str(build / "artifacts"),
    "distribution_directory": str(build / "dist"),
    "rocminfo": os.environ["ROCINFO"],
    "hipcc": os.environ["HIPCC"],
    "clang": os.environ["CLANG"],
    "runtime_validation": "not performed; physical MI50 hardware is not exercised by this build",
}
(reports / "build-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
PY

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    printf '\n## TheRock ARM64 gfx906 native core build\n\n'
    printf '%s\n' "- TheRock commit: \`$ROCK_REF\`"
    printf '%s\n' "- ROCm version: \`$ROCK_VERSION\`"
    printf '%s\n' "- Host: \`$(uname -m) / $PRETTY_NAME\`"
    printf '%s\n' "- Artifact manifests: \`$ARTIFACT_COUNT\`"
    printf '%s\n' "- rocminfo: \`$ROCINFO\` (AArch64)"
    printf '%s\n' "- hipcc: \`$HIPCC\`"
    printf '%s\n' "- clang: \`$CLANG\` (AArch64)"
    printf '%s\n' "- Output: \`$BUILD\`"
    printf '\nThis is a native ARM64 build proof. It is not an MI50 runtime test.\n'
  } >> "$GITHUB_STEP_SUMMARY"
fi

log "Native ARM64 gfx906 core build complete. Full outputs remain at $BUILD"
