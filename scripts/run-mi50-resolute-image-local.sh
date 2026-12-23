#!/usr/bin/env bash
set -Eeuo pipefail

# One-shot local MI50 Resolute image build. No persistent GitHub runner is
# needed; the build products and report remain on MI50_BUILDER_ROOT.

fail() { printf '[mi50-local] ERROR: %s\n' "$*" >&2; exit 1; }
log()  { printf '\n[mi50-local] %s\n' "$*"; }

usage() {
  cat <<'USAGE'
Usage: scripts/run-mi50-resolute-image-local.sh [all|rocm|image|patch] [--check-only] [--publish|--no-publish]

  all          Rebuild the ARM64 ROCm/HIP, rocBLAS and hipBLAS prefix, then build and audit the image (default).
  rocm         Build only the ARM64 ROCm/HIP, rocBLAS and hipBLAS prefix.
  image        Reuse a validated cached prefix and build/audit only the image.
  patch        Apply and validate the Armbian kernel patch stack only; no compile/image.
  --check-only Run resource and prerequisite checks without building anything.
  --publish    Publish the completed image as a GitHub alpha pre-release.
  --no-publish Build locally and retain the release assets without uploading.

Environment:
  MI50_BUILDER_ROOT    Persistent build storage (default: $HOME/mi50-builder).
  MI50_GITHUB_REPOSITORY Repository for prerelease publication (default: HelaFaye/mi50-arm).
  MI50_BUILD_JOBS      ROCm build parallelism (default: 4).
  MI50_LLVM_JOBS       LLVM build parallelism (default: 4).
  MI50_ARMBIAN_REF     Pinned Armbian framework commit/ref.
  MI50_ARMBIAN_TMP_BACKING  Armbian .tmp backing: disk (default) or tmpfs.
  MI50_ARMBIAN_TMP_DISK_SIZE Sparse ext4 .tmp size when disk-backed (default: 48G).
  MI50_ARMBIAN_TMPFS_SIZE  RAM tmpfs size only when backing=tmpfs (default: 4G).
  MI50_CONTAINERD_ROOT    Verified external containerd image/snapshot storage root.
  MI50_DOWNSTREAM_ID         Short downstream layer ID (unset for core-only image).
  MI50_DOWNSTREAM_ROOT       Clean Git checkout root for the downstream distribution.
  MI50_DOWNSTREAM_REPOSITORY Exact HTTPS origin URL for that checkout.
  MI50_DOWNSTREAM_COMMIT     Full 40-character downstream source commit.
  MI50_DOWNSTREAM_HOOK_PATH  Tracked relative path to its Bash image customizer.
  MI50_DOWNSTREAM_HOOK_SHA256 SHA-256 of the tracked customizer script.
  MI50_DOWNSTREAM_PAYLOAD_PATH Absolute path to an optional prebuilt downstream asset.
  MI50_DOWNSTREAM_PAYLOAD_NAME Safe basename used for the staged asset.
  MI50_DOWNSTREAM_PAYLOAD_SHA256 SHA-256 of the exact downstream asset.
USAGE
}

MODE=all
PUBLISH=0
CHECK_ONLY=0
MODE_SET=0
for arg in "$@"; do
  case "$arg" in
    all|rocm|image|patch)
      [ "$MODE_SET" -eq 0 ] || fail 'Specify only one build mode.'
      MODE=$arg
      MODE_SET=1
      ;;
    --check-only) CHECK_ONLY=1 ;;
    --publish) PUBLISH=1 ;;
    --no-publish) PUBLISH=0 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; fail "Unknown argument: $arg" ;;
  esac
done

if [ "$MODE" != all ] && [ "$MODE" != image ] && [ "$PUBLISH" -eq 1 ]; then
  fail '--publish applies only to completed image builds; use all or image mode.'
fi
if [ "$CHECK_ONLY" -eq 1 ] && [ "$PUBLISH" -eq 1 ]; then
  fail '--check-only cannot be combined with --publish.'
fi

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$REPO_ROOT"
source "$REPO_ROOT/scripts/mi50-docker-storage.sh"
source "$REPO_ROOT/scripts/mi50-downstream-layer.sh"
[ -f .git ] || [ -d .git ] || fail 'Run this script from a normal Git checkout.'
GIT_SHA=$(git rev-parse HEAD)
GIT_BRANCH=$(git branch --show-current)
# Submodules are checked out at detached pins by design. The immutable source
# SHA and clean-tree check provide reproducibility without creating a branch.
if [ -z "$GIT_BRANCH" ]; then
  GIT_BRANCH="detached-${GIT_SHA:0:12}"
fi
if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
  fail 'The checkout is dirty. Commit or stash all changes before building so the image manifest identifies its exact source.'
fi

case "$MODE" in
  all|image) mi50_validate_downstream_layer || fail 'Downstream image-layer validation failed.' ;;
  *) MI50_DOWNSTREAM_ENABLED=0; export MI50_DOWNSTREAM_ENABLED ;;
esac

BUILDER_ROOT=${MI50_BUILDER_ROOT:-$HOME/mi50-builder}
mkdir -p "$BUILDER_ROOT"
BUILDER_ROOT=$(cd "$BUILDER_ROOT" && pwd -P)
FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail 'Could not determine free space on the build filesystem.'
MIN_FREE_GIB=120
if [ "$MODE" = image ]; then
  MIN_FREE_GIB=50
elif [ "$MODE" = patch ]; then
  MIN_FREE_GIB=10
fi
MIN_FREE_KB=$((MIN_FREE_GIB * 1024 * 1024))
if [ "$FREE_KB" -lt "$MIN_FREE_KB" ]; then
  fail "Need at least $MIN_FREE_GIB GiB free at $BUILDER_ROOT for mode '$MODE'; found $((FREE_KB / 1024 / 1024)) GiB."
fi
[ "$(uname -m)" = x86_64 ] || fail "Expected an x86_64 build host; found $(uname -m)."
MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
[[ "$MEM_KB" =~ ^[0-9]+$ ]] || fail 'Could not determine system RAM.'
if [ "$MEM_KB" -lt $((24 * 1024 * 1024)) ]; then
  fail "Need at least 24 GiB RAM; found $((MEM_KB / 1024 / 1024)) GiB."
fi

for cmd in git bash python3 awk df findmnt readelf file sha256sum tar patch stat; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing host prerequisite: $cmd"
done

if [ "$MODE" = all ] || [ "$MODE" = rocm ]; then
  for cmd in clang clang++ ld.lld llvm-objcopy llvm-strip cmake ninja pkg-config; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Missing ROCm cross-build prerequisite: $cmd"
  done
  if ! command -v mmdebstrap >/dev/null 2>&1 && ! command -v debootstrap >/dev/null 2>&1; then
    fail 'Install mmdebstrap or debootstrap to create the Ubuntu Noble ARM64 sysroot.'
  fi
  if ! command -v qemu-aarch64-static >/dev/null 2>&1 && ! command -v qemu-aarch64 >/dev/null 2>&1; then
    fail 'Install qemu-user (qemu-aarch64 or qemu-aarch64-static) for the ARM64 sysroot smoke checks.'
  fi
  grep -qi amdgpu < <(clang --print-targets 2>/dev/null) || fail 'Host Clang has no AMDGPU backend.'
  printf '.text\n' | clang -x assembler -target amdgcn-amd-amdhsa -mcpu=gfx906 -c - -o /dev/null || fail 'Host Clang cannot assemble gfx906 input.'
  printf 'int f(void) { return 0; }\n' | clang --target=aarch64-linux-gnu -x c -c - -o /dev/null || fail 'Host Clang cannot compile AArch64 input.'
fi

DOCKER_ROOT=
DOCKER_FREE_KB=
if [ "$MODE" = all ] || [ "$MODE" = image ] || [ "$MODE" = patch ]; then
  if [ "$MODE" = patch ]; then
    for cmd in docker mount umount mountpoint sudo; do
      command -v "$cmd" >/dev/null 2>&1 || fail "Missing patch-validation host prerequisite: $cmd"
    done
  else
    for cmd in docker zstd fdisk blkid losetup mount umount mountpoint split sudo; do
      command -v "$cmd" >/dev/null 2>&1 || fail "Missing image-build host prerequisite: $cmd"
    done
  fi
  mi50_check_docker_storage "$BUILDER_ROOT" "$MODE"
  if [ "$MODE" = all ] || [ "$MODE" = image ]; then
    sudo -n losetup --version >/dev/null 2>&1 || fail 'Refresh sudo authorization before image build (sudo -v); losetup check failed.'
  fi
  sudo -n mount --version >/dev/null 2>&1 || fail 'Refresh sudo authorization before temporary mount (sudo -v); mount check failed.'
  sudo -n umount --version >/dev/null 2>&1 || fail 'Refresh sudo authorization before image build (sudo -v); umount check failed.'
fi

if [ "$PUBLISH" -eq 1 ]; then
  command -v gh >/dev/null 2>&1 || fail 'Install GitHub CLI (gh) before using --publish.'
  gh auth status >/dev/null 2>&1 || fail 'Authenticate GitHub CLI first (gh auth login) before using --publish.'
  REPOSITORY=${MI50_GITHUB_REPOSITORY:-HelaFaye/mi50-arm}
  gh api "repos/$REPOSITORY/commits/$GIT_SHA" --jq .sha >/dev/null  || fail "Commit $GIT_SHA is not visible in $REPOSITORY. Push the clean source commit before building with --publish."
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  log "Preflight passed for mode '$MODE'. No build or image writes were started."
  log "Build filesystem: $BUILDER_ROOT"
  log "Free build space: $((FREE_KB / 1024 / 1024)) GiB"
  log "Host RAM: $((MEM_KB / 1024 / 1024)) GiB"
  if [ -n "$DOCKER_ROOT" ]; then
    log "Docker data root: $DOCKER_ROOT"
    log "Docker storage free: $((DOCKER_FREE_KB / 1024 / 1024)) GiB"
  fi
  exit 0
fi

# The long Docker/kernel/rootfs build can outlive sudo's timestamp. Keep the
# existing authorization fresh without prompting or storing credentials.
sudo_keepalive() {
  while kill -0 "$1" 2>/dev/null; do
    sudo -n -v 2>/dev/null || true
    sleep 60
  done
}
sudo_keepalive "$$" &
SUDO_KEEPALIVE_PID=$!
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
RUN_ID="local-${RUN_STAMP}-$$"
REPORT_DIR="$BUILDER_ROOT/mi50-image-report-$RUN_ID"
export MI50_BUILDER_ROOT="$BUILDER_ROOT"
export GITHUB_RUN_ID="$RUN_ID"
export GITHUB_RUN_ATTEMPT=1
export MI50_IMAGE_REPORT_DIR="$REPORT_DIR"
export MI50_BUILD_JOBS=${MI50_BUILD_JOBS:-4}
export MI50_LLVM_JOBS=${MI50_LLVM_JOBS:-4}

log "Repository: $REPO_ROOT ($GIT_BRANCH @ ${GIT_SHA:0:12})"
log "Build storage: $BUILDER_ROOT ($(df -hP "$BUILDER_ROOT" | awk 'NR == 2 {print $4 " free on " $6}'))"
log "Host RAM: $((MEM_KB / 1024 / 1024)) GiB; build jobs: $MI50_BUILD_JOBS; LLVM jobs: $MI50_LLVM_JOBS"
log "Mode: $MODE; publish: $PUBLISH"

if [ "$MODE" = patch ]; then
  log 'Running Armbian kernel-patch validation only; ROCm prefix and image outputs are untouched.'
  bash "$REPO_ROOT/scripts/ci-build-mi50-resolute-image.sh" patch
  log 'Armbian kernel patch validation completed.'
  exit 0
fi

if [ "$MODE" = all ] || [ "$MODE" = rocm ]; then
  log 'Building the ARM64 ROCm/HIP prefix, rocBLAS, hipBLAS and gfx906 Tensile kernels.'
  bash "$REPO_ROOT/scripts/ci-build-mi50-resolute-image.sh" rocm
fi

if [ "$MODE" = rocm ]; then
  log 'ROCm prefix build completed. No image was assembled.'
  exit 0
fi

if [ "$MODE" = all ] || [ "$MODE" = image ]; then
  log 'Refreshing sudo authorization before the Armbian Docker image stage.'
  sudo -v
fi

log 'Building, auditing, compressing, and staging the Resolute image.'
bash "$REPO_ROOT/scripts/ci-build-mi50-resolute-image.sh" image

MANIFEST=$(find "$REPORT_DIR" -maxdepth 1 -type f -name '*.manifest.json' -print -quit)
[ -n "$MANIFEST" ] || fail 'The image build did not stage a readiness manifest.'
[ -s "$REPORT_DIR/README-download.txt" ] || fail 'The image build did not stage download instructions.'
[ -s "$REPORT_DIR/README-notices.txt" ] || fail 'The image SBOM/notice bundle is missing its scope README.'
[ -s "$REPORT_DIR/mi50-image-sbom.spdx.json" ] || fail 'The artifact-derived SPDX SBOM is missing.'
NOTICE_ASSETS=("$REPORT_DIR"/mi50-resolute-notices-*.tar.gz)
if [ "${#NOTICE_ASSETS[@]}" -ne 1 ] || [ ! -s "${NOTICE_ASSETS[0]}" ]; then
  fail 'Exactly one non-empty image-bound notice archive is required.'
fi
(
  cd "$REPORT_DIR"
  sha256sum --check mi50-image-sbom.spdx.json.sha256
  sha256sum --check "$(basename "${NOTICE_ASSETS[0]}").sha256"
) || fail 'The image SBOM/notice bundle checksum failed.'

readiness=$(python3 - "$MANIFEST" <<'PY'
import json, re, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text())
if data.get('kernel_source_ref') != 'commit:a3c82e3f4eda6662daba4bc5b67b4078cc76aa60':
    raise SystemExit('Image manifest does not record the pinned Linux 6.18.68 source.')
if data.get('rocm_source_tag') != '6.3.3':
    raise SystemExit('Image manifest does not record ROCm 6.3.3.')
source_commits = data.get('rocm_source_commits', {})
required_source_pins = {
    'ROCM_CMAKE_COMMIT', 'LLVM_PROJECT_COMMIT', 'ROCR_RUNTIME_COMMIT',
    'ROCMINFO_COMMIT', 'HIP_COMMIT', 'CLR_COMMIT', 'ROCBLAS_COMMIT',
    'TENSILE_COMMIT', 'HIPBLAS_COMMON_COMMIT', 'HIPBLAS_COMMIT', 'MSGPACK_COMMIT',
}
if set(source_commits) != required_source_pins or any(
    not isinstance(value, str) or not re.fullmatch(r'[0-9a-f]{40}', value)
    for value in source_commits.values()
):
    raise SystemExit('Image manifest is missing valid immutable ROCm/BLAS source commits.')
readiness = data.get('readiness', {})
gates = readiness.get('gates', {})
expected = {
    'included_source_component_compile': (40, 'passed'),
    'image_integrity': (30, 'passed'),
    'orangepi5_plus_boot': (15, 'not_tested'),
    'mi50_pcie_driver_kfd': (7, 'not_tested'),
    'mi50_hip_workload': (8, 'not_tested'),
}
if readiness.get('tier') != 'alpha' or readiness.get('score') != 70 or readiness.get('max_score') != 100:
    raise SystemExit('Manifest does not declare the expected alpha readiness score of 70/100.')
for name, (weight, status) in expected.items():
    gate = gates.get(name, {})
    if gate.get('weight') != weight or gate.get('status') != status:
        raise SystemExit(f'Unexpected readiness evidence for {name}: {gate}')
hardware = {
    'orangepi5_plus_boot': ('required_cold_boots', 3),
    'mi50_pcie_driver_kfd': ('required_cold_starts', 5),
    'mi50_hip_workload': ('required_hip_smoke_passes', 10),
}
for name, (field, required) in hardware.items():
    if gates[name].get(field) != required:
        raise SystemExit(f'Unexpected hardware qualification threshold for {name}.')
if gates['mi50_hip_workload'].get('required_inference_soak_minutes') != 30:
    raise SystemExit('The release-candidate inference soak threshold must be 30 minutes.')
if gates['mi50_hip_workload'].get('gpu_parity_passed') is not False:
    raise SystemExit('Alpha manifest must not claim GPU parity before hardware testing.')
components = gates['included_source_component_compile'].get('components', [])
expected_components = {
    'arm64_rocm_hip_core_prefix', 'arm64_rocblas', 'arm64_hipblas',
    'gfx906_tensile_kernels', 'mi50_amdgpu_kernel_module',
}
if set(components) != expected_components:
    raise SystemExit(f'Unexpected component set in the MI50 platform image: {components}')
component_validation = data.get('component_compile_validation', {})
required_component_results = {
    'arm64_rocm_hip_core', 'arm64_rocblas', 'arm64_hipblas',
    'aarch64_fortran_link_smoke', 'gfx906_tensile_kernels', 'amdgpu_kernel_module',
}
if not required_component_results.issubset(component_validation) or any(
    component_validation[name] != 'passed' for name in required_component_results
):
    raise SystemExit('One or more required ROCm/AMDGPU component build validations are missing or failed.')
integrity_checks = set(gates['image_integrity'].get('checks', []))
required_checks = {
    'fresh_image_identity', 'gpt_partition_table', 'ext4_root_partition',
    'resolute_release_identity', 'aarch64_rocm_elf',
    'aarch64_rocblas_hipblas_elf', 'gfx906_tensile_kernel_present',
    'target_rootfs_elf_dependency_closure', 'contained_rocm_symlinks',
    'mi50_systemd_udev_integration', 'amdgpu_kernel_module_present',
    'zstd_integrity', 'sha256_and_split_reassembly',
    'docker_tmp_mount_dev_exec',
}
if not required_checks.issubset(integrity_checks):
    raise SystemExit(f'Image-integrity manifest omits required checks: {required_checks - integrity_checks}')
score = sum(g.get('weight', 0) for g in gates.values() if g.get('status') == 'passed')
if score != readiness['score']:
    raise SystemExit(f'Readiness score mismatch: gates total {score}, manifest says {readiness["score"]}.')
if sum(g.get('weight', 0) for g in gates.values()) != 100:
    raise SystemExit('Readiness gate weights do not sum to 100.')
print(f"{readiness['tier']} {readiness['score']}/{readiness['max_score']}")
PY
) || fail 'Readiness manifest did not pass alpha publication policy.'

log "Image readiness: $readiness"
log "Image release assets and manifest: $REPORT_DIR"

if [ "$PUBLISH" -eq 1 ]; then
  REPOSITORY=${MI50_GITHUB_REPOSITORY:-HelaFaye/mi50-arm}
  TAG="mi50-resolute-alpha-${GIT_SHA:0:12}-$RUN_ID"
  shopt -s nullglob
  ASSETS=("$REPORT_DIR"/*)
  [ "${#ASSETS[@]}" -gt 0 ] || fail 'No release assets were staged.'
  log "Publishing GitHub alpha pre-release: $TAG"
  gh release create "$TAG" "${ASSETS[@]}" \
    --repo "$REPOSITORY" \
    --title "MI50 Resolute Orange Pi 5 Plus ALPHA PRE-RELEASE 70/100 (hardware untested)" \
    --notes-file "$REPORT_DIR/README-download.txt" \
    --target "$GIT_SHA" \
    --prerelease
  log "Published: https://github.com/$REPOSITORY/releases/tag/$TAG"
else
  log 'Local image build complete; no GitHub release was created.'
  printf 'To publish later: gh release create mi50-resolute-alpha-%s-%s %s/* --repo %s --title %s --notes-file %s/README-download.txt --target %s --prerelease\n' \
    "${GIT_SHA:0:12}" "$RUN_ID" "$REPORT_DIR" "${MI50_GITHUB_REPOSITORY:-HelaFaye/mi50-arm}" \
    'MI50 Resolute Orange Pi 5 Plus ALPHA PRE-RELEASE 70/100 (hardware untested)' "$REPORT_DIR" "$GIT_SHA"
fi

log 'Finished.'