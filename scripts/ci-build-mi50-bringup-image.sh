#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[mi50-bringup-build] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[mi50-bringup-build] %s\n' "$*"; }

MODE=$1
case "$MODE" in check|image) ;; *) fail 'Usage: ci-build-mi50-bringup-image.sh check|image' ;; esac

REPO_ROOT=$(git -C "$(dirname -- "$0")/.." rev-parse --show-toplevel)
REPO_SHA=$(git -C "$REPO_ROOT" rev-parse HEAD)
BUILD_SOURCE_SHA=$(printenv MI50_BUILD_SOURCE_COMMIT 2>/dev/null || true)
[ -n "$BUILD_SOURCE_SHA" ] || BUILD_SOURCE_SHA=$REPO_SHA
[[ "$BUILD_SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "MI50_BUILD_SOURCE_COMMIT must be a full 40-character SHA: $BUILD_SOURCE_SHA"
source "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env"
[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ] || fail 'mi50-arm checkout must be clean and committed'
ARMBIAN_REF=$(printenv MI50_ARMBIAN_REF 2>/dev/null || true)
[ -n "$ARMBIAN_REF" ] || ARMBIAN_REF=$MI50_ARMBIAN_FRAMEWORK_COMMIT
[ "$ARMBIAN_REF" = "$MI50_ARMBIAN_FRAMEWORK_COMMIT" ] || fail "Bring-up image Armbian pin is fixed at $MI50_ARMBIAN_FRAMEWORK_COMMIT; refusing $ARMBIAN_REF"

BUILDER_ROOT=$(printenv MI50_BUILDER_ROOT 2>/dev/null || true)
[ -n "$BUILDER_ROOT" ] || BUILDER_ROOT=/mnt/mi50-builder
AREA="$BUILDER_ROOT/ArmbianOPi5P"
CLEAN_OVERRIDE=$(printenv MI50_ARMBIAN_BUILD_ROOT 2>/dev/null || true)
CLEAN=${CLEAN_OVERRIDE:-"$AREA/build-mi50-bringup-$REPO_SHA-$ARMBIAN_REF"}
if [ -n "$CLEAN_OVERRIDE" ]; then
  [ ! -L "$CLEAN" ] || fail "Refusing symlink Armbian build root: $CLEAN"
  [ -d "$CLEAN" ] || fail "Requested existing Armbian build root does not exist: $CLEAN"
  CLEAN=$(cd "$CLEAN" && pwd -P)
  case "$CLEAN" in "$AREA"/build-mi50-bringup-*) ;; *) fail "Armbian build root override must be a build-mi50-bringup-* directory inside $AREA" ;; esac
fi
TMP_PATH="$CLEAN/.tmp"
TMP_DISK="$AREA/mi50-bringup-tmp-$REPO_SHA.ext4"
KERNEL_SOURCE_REF=commit:$MI50_KERNEL_SOURCE_COMMIT
RUN_ID=$(printenv GITHUB_RUN_ID 2>/dev/null || true)
[ -n "$RUN_ID" ] || RUN_ID=manual
RUN_ATTEMPT=$(printenv GITHUB_RUN_ATTEMPT 2>/dev/null || true)
[ -n "$RUN_ATTEMPT" ] || RUN_ATTEMPT=1
REPORT_DIR=$(printenv MI50_BRINGUP_REPORT_DIR 2>/dev/null || true)
[ -n "$REPORT_DIR" ] || REPORT_DIR="$BUILDER_ROOT/mi50-bringup-report-$RUN_ID-$RUN_ATTEMPT"

[ -d "$BUILDER_ROOT" ] || fail "Builder root does not exist: $BUILDER_ROOT"
[ -w "$BUILDER_ROOT" ] || fail "Builder root is not writable: $BUILDER_ROOT"
FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail "Could not determine free space at $BUILDER_ROOT"
MIN_FREE_KB=$((50 * 1024 * 1024))
[ "$FREE_KB" -ge "$MIN_FREE_KB" ] || fail "Armbian headless image build needs about 50 GiB free; found $((FREE_KB / 1024 / 1024)) GiB"

MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
[[ "$MEM_KB" =~ ^[0-9]+$ ]] || fail 'Could not determine available RAM'
[ "$MEM_KB" -ge $((8 * 1024 * 1024)) ] || fail 'Armbian image build requires at least 8 GiB RAM (more is recommended for kernel builds)'
BUILD_THREADS=$(printenv MI50_BUILD_THREADS 2>/dev/null || true)
[ -n "$BUILD_THREADS" ] || BUILD_THREADS=6
[[ "$BUILD_THREADS" =~ ^[0-9]+$ ]] || fail "MI50_BUILD_THREADS must be an integer of at least 6; found $BUILD_THREADS"
[ "$BUILD_THREADS" -ge 6 ] || fail "MI50_BUILD_THREADS must be at least 6; found $BUILD_THREADS"
AVAILABLE_THREADS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
[[ "$AVAILABLE_THREADS" =~ ^[0-9]+$ ]] || fail 'Could not determine the available logical CPU count'
[ "$AVAILABLE_THREADS" -ge "$BUILD_THREADS" ] || fail "Requested $BUILD_THREADS build threads but only $AVAILABLE_THREADS logical CPUs are online"
[ "$(uname -m)" = x86_64 ] || fail "This image-builder job expects x86_64; found $(uname -m)"

for cmd in git python3 sha256sum fdisk blkid losetup mount umount mountpoint mkfs.ext4 truncate zstd docker sudo find awk getconf sed sort cut stat realpath; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing image-builder prerequisite: $cmd"
done
docker info >/dev/null 2>&1 || fail 'Docker daemon is unavailable to the runner user'
sudo -n losetup --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for loop-device verification'
sudo -n mount --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for the isolated Armbian .tmp mount'
sudo -n umount --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for .tmp cleanup'
sudo -n losetup -f >/dev/null 2>&1 || fail 'Could not reserve/create a loop-device node for Armbian'

log "Preflight passed: mode=$MODE RAM=$((MEM_KB / 1024 / 1024))GiB free=$((FREE_KB / 1024 / 1024))GiB threads=$BUILD_THREADS/$AVAILABLE_THREADS"
log "MI50 platform source=$BUILD_SOURCE_SHA builder=$REPO_SHA Armbian=$ARMBIAN_REF kernel=$KERNEL_SOURCE_REF"
if [ "$MODE" = check ]; then
  exit 0
fi

RUN_DIR=$(printenv MI50_BRINGUP_RUN_DIR 2>/dev/null || true)
[ -n "$RUN_DIR" ] || fail "Set MI50_BRINGUP_RUN_DIR to the persistent staged-CI run directory"
RUNNER_NAME=$(printenv MI50_RUNNER_NAME 2>/dev/null || printenv RUNNER_NAME 2>/dev/null || true)
[ -n "$RUNNER_NAME" ] || fail "Set MI50_RUNNER_NAME to the stable build-host identity"
RUN_ID=$(printenv GITHUB_RUN_ID 2>/dev/null || true)
[ -n "$RUN_ID" ] || RUN_ID=manual
RUN_ATTEMPT=$(printenv GITHUB_RUN_ATTEMPT 2>/dev/null || true)
[ -n "$RUN_ATTEMPT" ] || RUN_ATTEMPT=1
python3 "$REPO_ROOT/scripts/verify-mi50-bringup-stage-gates.py" \
  --run-dir "$RUN_DIR" --stages kernel,bootchain,firmware \
  --repo-commit "$BUILD_SOURCE_SHA" --armbian-commit "$ARMBIAN_REF" \
  --run-id "$RUN_ID" --run-attempt "$RUN_ATTEMPT" --runner-name "$RUNNER_NAME"

mkdir -p "$AREA"
if [ -L "$CLEAN" ]; then
  fail "Refusing symlink as Armbian checkout: $CLEAN"
elif [ -e "$CLEAN" ]; then
  [ -d "$CLEAN/.git" ] || [ -f "$CLEAN/.git" ] || fail "Existing Armbian path is not a Git checkout: $CLEAN"
  [ "$(git -C "$CLEAN" remote get-url origin)" = 'https://github.com/armbian/build.git' ] \
    || fail "Unexpected Armbian origin URL in $CLEAN"
  if ! git -C "$CLEAN" diff --quiet || ! git -C "$CLEAN" diff --cached --quiet; then
    fail "Tracked local modifications exist in generated Armbian checkout: $CLEAN"
  fi
else
  log "Cloning an isolated pinned Armbian checkout: $CLEAN"
  git clone --filter=blob:none --no-checkout https://github.com/armbian/build.git "$CLEAN"
fi

log "Fetching immutable Armbian framework commit $ARMBIAN_REF"
git -C "$CLEAN" fetch --depth 1 origin "$ARMBIAN_REF"
git -C "$CLEAN" checkout --detach FETCH_HEAD
[ "$(git -C "$CLEAN" rev-parse HEAD)" = "$ARMBIAN_REF" ] || fail 'Armbian checkout did not land on the requested commit'
[ -z "$(git -C "$CLEAN" status --porcelain --untracked-files=no)" ] || fail 'Pinned Armbian checkout has tracked modifications'

log 'Preparing the headless MI50 overlay and kernel integration.'
MI50_REPO="$REPO_ROOT" MI50_CLEAN_BUILD="$CLEAN" MI50_ARMBIAN_REF="$ARMBIAN_REF" \
  bash "$REPO_ROOT/scripts/prepare-mi50-bringup-image.sh"

IMAGE_TMP_PATCH="$REPO_ROOT/armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"
RKBIN_SOURCE_PATCH="$REPO_ROOT/armbian/patches/0002-armbian-rkbin-explicit-commit-ref.patch"
[ -s "$IMAGE_TMP_PATCH" ] || fail "Missing Armbian .tmp compatibility patch: $IMAGE_TMP_PATCH"
[ -s "$RKBIN_SOURCE_PATCH" ] || fail "Missing Armbian rkbin source pin patch: $RKBIN_SOURCE_PATCH"
git -C "$CLEAN" apply --check "$IMAGE_TMP_PATCH" || fail 'Armbian .tmp bind-mount patch does not apply cleanly to the pinned framework'
git -C "$CLEAN" apply --check "$RKBIN_SOURCE_PATCH" || fail 'Armbian rkbin source pin patch does not apply cleanly to the pinned framework'

IMAGE_TMP_MOUNTED=0
IMAGE_TMP_PATCH_APPLIED=0
RKBIN_SOURCE_PATCH_APPLIED=0
BUILD_STARTED=$(date +%s)
cleanup() {
  rc=$?
  trap - EXIT
  if [ "$IMAGE_TMP_MOUNTED" -eq 1 ] && mountpoint -q "$TMP_PATH"; then
    sudo -n umount "$TMP_PATH" || rc=1
  fi
  if [ "$IMAGE_TMP_MOUNTED" -eq 1 ] && ! mountpoint -q "$TMP_PATH"; then
    IMAGE_TMP_MOUNTED=0
  fi
  if [ "$IMAGE_TMP_MOUNTED" -eq 0 ] && [ -f "$TMP_DISK" ] \
      && ! grep -q . < <(sudo -n losetup -j "$TMP_DISK" 2>/dev/null); then
    rm -f -- "$TMP_DISK" || rc=1
  fi
  if [ "$IMAGE_TMP_MOUNTED" -eq 0 ] && [ "$IMAGE_TMP_PATCH_APPLIED" -eq 1 ]; then
    if git -C "$CLEAN" apply --reverse --check "$IMAGE_TMP_PATCH" >/dev/null 2>&1; then
      git -C "$CLEAN" apply --reverse "$IMAGE_TMP_PATCH" || rc=1
      IMAGE_TMP_PATCH_APPLIED=0
    else
      printf '[mi50-bringup-build] WARNING: refusing to reverse a changed Armbian .tmp patch; inspect %s\n' "$CLEAN" >&2
      rc=1
    fi
  fi
  if [ "$IMAGE_TMP_MOUNTED" -eq 0 ] && [ "$RKBIN_SOURCE_PATCH_APPLIED" -eq 1 ]; then
    if git -C "$CLEAN" apply --reverse --check "$RKBIN_SOURCE_PATCH" >/dev/null 2>&1; then
      git -C "$CLEAN" apply --reverse "$RKBIN_SOURCE_PATCH" || rc=1
      RKBIN_SOURCE_PATCH_APPLIED=0
    else
      printf '[mi50-bringup-build] WARNING: refusing to reverse a changed rkbin pin patch; inspect %s\n' "$CLEAN" >&2
      rc=1
    fi
  fi
  exit "$rc"
}
trap cleanup EXIT

git -C "$CLEAN" apply "$RKBIN_SOURCE_PATCH"
RKBIN_SOURCE_PATCH_APPLIED=1
git -C "$CLEAN" apply "$IMAGE_TMP_PATCH"
IMAGE_TMP_PATCH_APPLIED=1

mkdir -p "$TMP_PATH"
mountpoint -q "$TMP_PATH" && fail "Refusing an existing mount at $TMP_PATH"
tmp_entry=$(find "$TMP_PATH" -mindepth 1 -maxdepth 1 -print -quit)
[ -z "$tmp_entry" ] || fail "Refusing to hide existing content in Armbian .tmp: $TMP_PATH"
if [ -e "$TMP_DISK" ] || [ -L "$TMP_DISK" ]; then
  fail "Scratch image already exists; inspect before reuse: $TMP_DISK"
fi
TMP_SIZE=$(printenv MI50_BRINGUP_TMP_SIZE 2>/dev/null || true)
[ -n "$TMP_SIZE" ] || TMP_SIZE=24G
[[ "$TMP_SIZE" =~ ^[1-9][0-9]*G$ ]] || fail "MI50_BRINGUP_TMP_SIZE must be a positive integer followed by G; found $TMP_SIZE"
truncate -s "$TMP_SIZE" "$TMP_DISK"
mkfs.ext4 -q -F -m 0 -L mi50-bringup-tmp "$TMP_DISK"
sudo -n mount -o loop,dev,exec,nosuid "$TMP_DISK" "$TMP_PATH"
IMAGE_TMP_MOUNTED=1
sudo -n chmod 1777 "$TMP_PATH"
tmp_options=$(findmnt -T "$TMP_PATH" --output OPTIONS --raw --notruncate --noheadings)
case "$tmp_options" in
  *nodev*|*noexec*) fail "Armbian .tmp mount lacks dev+exec: $tmp_options" ;;
esac
free_loop=$(sudo -n losetup -f) || fail 'Could not create a free loop device before starting Armbian Docker'
[ -b "$free_loop" ] || fail "Loop device has no host node: $free_loop"
log "Mounted Armbian .tmp with dev+exec on sparse $TMP_SIZE scratch storage."

log 'Building the Orange Pi 5 Plus headless Resolute image through Armbian Docker.'
(
  cd "$CLEAN"
  CPUTHREADS="$BUILD_THREADS" ./compile.sh mi50-bringup \
    ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF" PREFER_DOCKER=yes
)

sudo -n umount "$TMP_PATH"
IMAGE_TMP_MOUNTED=0
if git -C "$CLEAN" apply --reverse --check "$IMAGE_TMP_PATCH" >/dev/null 2>&1; then
  git -C "$CLEAN" apply --reverse "$IMAGE_TMP_PATCH"
  IMAGE_TMP_PATCH_APPLIED=0
else
  fail 'Armbian .tmp source no longer matches the reversible compatibility patch'
fi
if git -C "$CLEAN" apply --reverse --check "$RKBIN_SOURCE_PATCH" >/dev/null 2>&1; then
  git -C "$CLEAN" apply --reverse "$RKBIN_SOURCE_PATCH"
  RKBIN_SOURCE_PATCH_APPLIED=0
else
  fail 'Armbian rkbin extension no longer matches the reversible pin patch'
fi
trap - EXIT

IMAGE=$(find "$CLEAN/output/images" -maxdepth 1 -type f \
  -name '*Orangepi5-plus*resolute*current*.img' \
  -printf '%T@ %p\n' 2>/dev/null | awk -v start="$BUILD_STARTED" '$1 >= start { $1=""; sub(/^ /,""); print }' | sort -nr | sed -n '1p')
if [ -z "$IMAGE" ] || [ ! -f "$IMAGE" ]; then
  fail 'Could not locate a fresh Orange Pi 5 Plus Resolute image'
fi
IMAGE=$(realpath "$IMAGE")
log "Built image: $IMAGE"

log 'Verifying Armbian build provenance and MI50 kernel patch compilation.'
BUILD_LOG=$(find "$CLEAN/output/logs" -maxdepth 1 -type f -name 'log-build-*.log.ans' \
  -printf '%T@ %p\n' 2>/dev/null | sort -nr | sed -n '1p' | cut -d ' ' -f 2-)
if [ -z "$BUILD_LOG" ] || [ ! -f "$BUILD_LOG" ]; then
  fail 'Armbian build log is missing'
fi
BUILD_LOG_TEXT="$BUILD_LOG.mi50.txt"
sed 's/\x1b\[[0-9;]*m//g' "$BUILD_LOG" > "$BUILD_LOG_TEXT"
grep -Fq 'userpatches/config/sources/families/rockchip-rk3588.conf' "$BUILD_LOG_TEXT" \
  || fail 'Armbian log does not show the Orange Pi 5 Plus family override'
KERNEL_PKG_VERSION=$(grep -o 'linux-image-current-rockchip64 = [^ ]*' "$BUILD_LOG_TEXT" | tail -n 1 | awk '{print $3}')
[[ "$KERNEL_PKG_VERSION" =~ ^6\.18\.70-[A-Za-z0-9-]+$ ]] || fail 'Could not identify Linux 6.18.70 kernel package installed into image'
KERNEL_STAGE_LOG="$RUN_DIR/kernel/armbian-build.log"
KERNEL_STAGE_LOG_ANS="$RUN_DIR/kernel/armbian-build.log.ans"
[ -f "$KERNEL_STAGE_LOG" ] || fail "Audited kernel-stage log is missing: $KERNEL_STAGE_LOG"
[ -f "$KERNEL_STAGE_LOG_ANS" ] || fail "Raw audited kernel-stage log is missing: $KERNEL_STAGE_LOG_ANS"
KERNEL_EVIDENCE_DIR="$AREA/mi50-bringup-kernel-logs"
mkdir -p "$KERNEL_EVIDENCE_DIR"
KERNEL_EVIDENCE="$KERNEL_EVIDENCE_DIR/kernel-$KERNEL_PKG_VERSION.log.ans"
cp -f -- "$KERNEL_STAGE_LOG_ANS" "$KERNEL_EVIDENCE"
KERNEL_ATTESTATION="$RUN_DIR/kernel/attestation.json"
[ -f "$KERNEL_ATTESTATION" ] || fail "Kernel stage attestation is missing: $KERNEL_ATTESTATION"
KERNEL_AUDIT=$(python3 - "$KERNEL_ATTESTATION" "$RUN_DIR/kernel" <<'PY'
import json
from pathlib import Path
import sys

attestation = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
stage_dir = Path(sys.argv[2]).resolve()
report_path = Path(attestation.get("audit_report", "")).resolve()
if not report_path.is_file():
    raise SystemExit("kernel attestation points to a missing audit report")
try:
    report_path.relative_to(stage_dir)
except ValueError:
    raise SystemExit("kernel attestation audit report is outside its stage directory")
print(report_path)
PY
)
python3 - "$KERNEL_AUDIT" "$MI50_KERNEL_SOURCE_URL" "$KERNEL_SOURCE_REF" "$BUILD_SOURCE_SHA" "$ARMBIAN_REF" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
expected_url, expected_ref, expected_repo, expected_armbian = sys.argv[2:]
report = json.loads(path.read_text(encoding="utf-8"))
source = report.get("sources", {}).get("kernel", {})
checks = {item.get("id"): item.get("status") for item in report.get("checks", [])}
required = (
    "kernel-source-checkout",
    "kernel-source-framework-selection",
    "gtt-patch-applied-to-kernel-source",
    "gtt-patch-in-log",
    "amdgpu-ttm-compile-in-log",
)
failures = []
if report.get("component_status") != "PASS":
    failures.append("kernel component report is not PASS")
if report.get("repo_commit") != expected_repo:
    failures.append("MI50 repository commit mismatch")
if report.get("armbian_commit") != expected_armbian:
    failures.append("Armbian framework commit mismatch")
if source.get("repository") != expected_url:
    failures.append("kernel repository URL mismatch")
if source.get("ref") != expected_ref:
    failures.append("kernel source ref mismatch")
if source.get("commit") != expected_ref.removeprefix("commit:"):
    failures.append("kernel source commit mismatch")
for check in required:
    if checks.get(check) != "PASS":
        failures.append(f"kernel audit check did not pass: {check}")
if failures:
    raise SystemExit("; ".join(failures))
print("PASS: stage-gated kernel report binds pinned source, applied GTT patch, and AMDGPU TTM compilation")
PY
if grep -Fq 'rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector' "$KERNEL_LOG_TEXT" \
  || grep -Fq 'rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling' "$KERNEL_LOG_TEXT"; then
  fail 'Kernel evidence contains the retired rk3588-1301/1302 HDMI workarounds'
fi

log 'Running read-only headless image integrity audit.'
bash "$REPO_ROOT/scripts/verify-mi50-bringup-image.sh" "$IMAGE"

IMAGE_SHA=$(sha256sum "$IMAGE" | awk '{print $1}')
COMPRESSED="$IMAGE.zst"
zstd -T0 -3 -f "$IMAGE" -o "$COMPRESSED"
zstd -t "$COMPRESSED"
COMPRESSED_SHA=$(sha256sum "$COMPRESSED" | awk '{print $1}')
BOOT_REGION_SHA=$(dd if="$IMAGE" bs=1M count=8 status=none | sha256sum | awk '{print $1}')
IMAGE_SHA_FILE="$IMAGE.sha256"
COMPRESSED_SHA_FILE="$COMPRESSED.sha256"
printf '%s  %s\n' "$IMAGE_SHA" "$(basename "$IMAGE")" > "$IMAGE_SHA_FILE"
printf '%s  %s\n' "$COMPRESSED_SHA" "$(basename "$COMPRESSED")" > "$COMPRESSED_SHA_FILE"

mkdir -p "$(dirname "$REPORT_DIR")"
[ ! -L "$REPORT_DIR" ] || fail "Refusing symlink as report directory: $REPORT_DIR"
if [ -e "$REPORT_DIR" ]; then
  [ -d "$REPORT_DIR" ] || fail "Report path is not a directory: $REPORT_DIR"
  [ -z "$(find "$REPORT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ] || fail "Report directory is not empty: $REPORT_DIR"
else
  mkdir -p "$REPORT_DIR"
fi

export IMAGE IMAGE_SHA COMPRESSED COMPRESSED_SHA BOOT_REGION_SHA REPO_SHA BUILD_SOURCE_SHA ARMBIAN_REF KERNEL_SOURCE_REF KERNEL_PKG_VERSION CLEAN BUILD_THREADS
python3 - "$REPORT_DIR/manifest.json" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

def git(path: str) -> str:
    return subprocess.check_output(["git", "-C", path, "rev-parse", "HEAD"], text=True).strip()

manifest = {
    "schema": "mi50-bringup-build-v1",
    "profile": "headless",
    "board": "orangepi5-plus",
    "distribution": "Ubuntu 26.04 Resolute",
    "mi50_arm_commit": os.environ["BUILD_SOURCE_SHA"],
    "builder_commit": os.environ["REPO_SHA"],
    "armbian_commit": os.environ["ARMBIAN_REF"],
    "kernel_source_ref": os.environ["KERNEL_SOURCE_REF"],
    "kernel_package_version": os.environ["KERNEL_PKG_VERSION"],
    "build_threads": int(os.environ["BUILD_THREADS"]),
    "armbian_worktree_commit": git(os.environ["CLEAN"]),
    "image_file": Path(os.environ["IMAGE"]).name,
    "image_sha256": os.environ["IMAGE_SHA"],
    "compressed_image_file": Path(os.environ["COMPRESSED"]).name,
    "compressed_image_sha256": os.environ["COMPRESSED_SHA"],
    "first_8_mib_sha256": os.environ["BOOT_REGION_SHA"],
    "hardware_validation": "not_tested",
    "rocm_payload_included": False,
}

ci_evidence_path = os.environ.get("MI50_CI_EVIDENCE_PATH")
if ci_evidence_path:
    evidence_path = Path(ci_evidence_path)
    if not evidence_path.is_file():
        raise SystemExit(f"free-CI evidence file is missing: {evidence_path}")
    evidence_bytes = evidence_path.read_bytes()
    evidence = json.loads(evidence_bytes)
    if evidence.get("schema") != "mi50-headless-free-ci-evidence-v1":
        raise SystemExit("free-CI evidence schema is not recognized")
    if evidence.get("head_sha") != os.environ["REPO_SHA"]:
        raise SystemExit("free-CI evidence does not match the built MI50 source commit")
    if evidence.get("workflow", {}).get("conclusion") != "success":
        raise SystemExit("free-CI evidence does not record a successful standard CI run")
    manifest["free_ci_evidence"] = {
        "file": "ci-evidence.json",
        "sha256": hashlib.sha256(evidence_bytes).hexdigest(),
        "branch": evidence["branch"],
        "head_sha": evidence["head_sha"],
        "workflow_run_id": evidence["workflow"]["run_id"],
        "workflow_run_url": evidence["workflow"]["url"],
        "required_jobs": [
            {"name": item["name"], "job_id": item["job_id"], "url": item["url"]}
            for item in evidence["required_jobs"]
        ],
    }
    (Path(sys.argv[1]).parent / "ci-evidence.json").write_bytes(evidence_bytes)

Path(sys.argv[1]).write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY

cp -f -- "$COMPRESSED" "$REPORT_DIR/"
cp -f -- "$IMAGE_SHA_FILE" "$REPORT_DIR/"
cp -f -- "$COMPRESSED_SHA_FILE" "$REPORT_DIR/"
cp -f -- "$BUILD_LOG" "$REPORT_DIR/armbian-build.log.ans"
cp -f -- "$KERNEL_EVIDENCE" "$REPORT_DIR/armbian-kernel-build.log.ans"
printf '%s  first-8-MiB-of-raw-image\n' "$BOOT_REGION_SHA" > "$REPORT_DIR/boot-region.sha256"
cat > "$REPORT_DIR/README.txt" <<DOWNLOAD
MI50 Headless Bring-up Image
============================

Board: Orange Pi 5 Plus (RK3588)
Distribution: Ubuntu 26.04 Resolute, minimal CLI
Kernel: Linux 6.18.70
GPU: AMD Instinct MI50 / Vega 20 / gfx906
Hardware validation: NOT TESTED

This image retains the board-specific Armbian boot chain and contains the
MI50 AMDGPU/KFD kernel integration, Vega20 firmware, PCIe/Vulkan diagnostics,
a boot-time read-only collector, and an ncurses result viewer.

The full ROCm/HIP developer stack is intentionally not included. ROCm discovery
will be reported as unavailable until an optional ROCm runtime is installed.
A successful image build or QEMU userspace test is not physical GPU qualification.

Verify and decompress:
  sha256sum -c $(basename "$COMPRESSED_SHA_FILE")
  zstd -t $(basename "$COMPRESSED")
  zstd -d -f $(basename "$COMPRESSED") -o $(basename "$IMAGE")
  sha256sum -c $(basename "$IMAGE_SHA_FILE")

After flashing and first boot:
  sudo mi50-bringup-collect
  sudo mi50-bringup-dashboard

Reports are written under /var/log/mi50-bringup. They can contain hardware
identifiers and kernel logs; review and redact before sharing.
DOWNLOAD

log 'Headless image build, verification and artifact staging passed.'
printf 'Image: %s\nRaw SHA-256: %s\nCompressed: %s\nCompressed SHA-256: %s\nManifest: %s/manifest.json\nReport directory: %s\n' \
  "$IMAGE" "$IMAGE_SHA" "$COMPRESSED" "$COMPRESSED_SHA" "$REPORT_DIR/manifest.json" "$REPORT_DIR"
GITHUB_STEP_SUMMARY=$(printenv GITHUB_STEP_SUMMARY 2>/dev/null || true)
if [ -n "$GITHUB_STEP_SUMMARY" ]; then
  {
    printf '\n## MI50 headless bring-up image\n\n'
    printf '| Item | Value |\n|---|---|\n'
    printf '| Image profile | Headless Resolute / Orange Pi 5 Plus |\n'
    printf '| MI50 source | %s |\n' "$REPO_SHA"
    printf '| Armbian source | %s |\n' "$ARMBIAN_REF"
    printf '| Kernel | 6.18.70 |\n'
    printf '| Image SHA-256 | %s |\n' "$IMAGE_SHA"
    printf '| Compressed SHA-256 | %s |\n' "$COMPRESSED_SHA"
    printf '| Physical hardware validation | Not tested |\n'
  } >> "$GITHUB_STEP_SUMMARY"
fi
