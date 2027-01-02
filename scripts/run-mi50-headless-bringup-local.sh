#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[mi50-headless-local] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[mi50-headless-local] %s\n' "$*"; }

usage() {
  cat <<'USAGE'
Usage: scripts/run-mi50-headless-bringup-local.sh [--check-only] [--resume]

Pulls an exact, clean snapshot of the selected mi50-arm branch, verifies that
the required free-CI jobs passed for that exact commit, then builds and audits
the headless Orange Pi 5 Plus image locally. It never publishes the image.

Options:
  --check-only  Pull source and verify pins, CI evidence and host prerequisites;
                do not start any Armbian component or image build.
  --resume      Reuse a previously audited kernel stage; requires the resume
                environment variables listed below and a valid kernel attestation.
  -h, --help    Show this help.

Environment:
  MI50_SOURCE_REF       Git branch to pull (default: main).
  MI50_BUILDER_ROOT     Persistent build storage (default: $HOME/mi50-builder).
  MI50_BUILD_THREADS    Armbian build threads (default/minimum: 6).
  MI50_BUILD_SOURCE_COMMIT  Original platform source SHA for a resumed run.
  MI50_RESUME_RUN_DIR   Existing run directory containing the retained kernel stage.
  MI50_RESUME_RUN_ID    Original local run ID (e.g. local-20261227T195950Z-1619137).
  MI50_RESUME_RUN_ATTEMPT Original run attempt (default: 1).
  MI50_ARMBIAN_BUILD_ROOT
                        Existing pinned checkout below ArmbianOPi5; enables
                        cache-reuse mode after strict origin/pin/cache validation.
  GH_TOKEN or GITHUB_TOKEN  Optional GitHub token for Actions API rate limits.
  MI50_CONTAINERD_ROOT  Optional external Docker containerd image/snapshot root.

Requirements:
  x86_64 Linux, 24 GiB RAM, Docker, curl, Git, and build utilities. Fresh
  Armbian worktrees require 120 GiB free; verified existing cache reuse
  requires 80 GiB free.
  Python 3, Zstandard, ext4/loop/mount utilities, and sudo access for loop
  mounts. Arch Linux is supported via Armbian's Debian Trixie Docker build path.

The CI evidence gate requires successful exact-commit results from:
  - standard source/static checks;
  - ARM64 QEMU discovery/KFD tests;
  - ARM64 AMDGPU TTM object compilation;
  - the native ARM64 Resolute customizer test.

The gfx906 compile workflow is not required: this headless image excludes ROCm
userspace. Existing free-CI jobs upload no reusable image/kernel binaries, so
their pass results are recorded as evidence; the pinned Armbian build still
produces the actual kernel, boot-chain, firmware and image artifacts.
USAGE
}

CHECK_ONLY=0
RESUME=0
for arg in "$@"; do
  case "$arg" in
    --check-only) CHECK_ONLY=1 ;;
    --resume) RESUME=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; fail "Unknown argument: $arg" ;;
  esac
done
if [ "$RESUME" -eq 1 ]; then
  [ "$CHECK_ONLY" -eq 0 ] || log 'Resume preflight only; no build stages will start.'
  RESUME_RUN_DIR=$(printenv MI50_RESUME_RUN_DIR 2>/dev/null || true)
  RESUME_RUN_ID=$(printenv MI50_RESUME_RUN_ID 2>/dev/null || true)
  RESUME_RUN_ATTEMPT=$(printenv MI50_RESUME_RUN_ATTEMPT 2>/dev/null || true)
  [ -n "$RESUME_RUN_DIR" ] || fail '--resume requires MI50_RESUME_RUN_DIR'
  [ ! -L "$RESUME_RUN_DIR" ] || fail '--resume refuses a symlinked MI50_RESUME_RUN_DIR'
  [ -n "$RESUME_RUN_ID" ] || fail '--resume requires MI50_RESUME_RUN_ID'
  RESUME_ARMBIAN_BUILD_ROOT=$(printenv MI50_ARMBIAN_BUILD_ROOT 2>/dev/null || true)
  [ -n "$RESUME_ARMBIAN_BUILD_ROOT" ] || fail '--resume requires MI50_ARMBIAN_BUILD_ROOT to reuse the existing pinned Armbian checkout'
  [ ! -L "$RESUME_ARMBIAN_BUILD_ROOT" ] || fail '--resume refuses a symlinked MI50_ARMBIAN_BUILD_ROOT'
  [ -d "$RESUME_ARMBIAN_BUILD_ROOT" ] || fail '--resume MI50_ARMBIAN_BUILD_ROOT does not exist'
  [ -n "$RESUME_RUN_ATTEMPT" ] || RESUME_RUN_ATTEMPT=1
  [[ "$RESUME_RUN_ID" =~ ^[A-Za-z0-9._-]+$ ]] || fail 'MI50_RESUME_RUN_ID contains unsupported characters'
  [[ "$RESUME_RUN_ATTEMPT" =~ ^[0-9]+$ ]] || fail 'MI50_RESUME_RUN_ATTEMPT must be an integer'
fi

SOURCE_REF=$(printenv MI50_SOURCE_REF 2>/dev/null || true)
[ -n "$SOURCE_REF" ] || SOURCE_REF=main
REPO_URL=https://github.com/HelaFaye/mi50-arm.git
API_BASE=https://api.github.com/repos/HelaFaye/mi50-arm
BUILDER_ROOT=$(printenv MI50_BUILDER_ROOT 2>/dev/null || true)
[ -n "$BUILDER_ROOT" ] || BUILDER_ROOT="$HOME/mi50-builder"

for cmd in git curl python3 sha256sum awk df docker sudo losetup mount umount \
  mountpoint mkfs.ext4 truncate findmnt find sed sort cut tee fdisk blkid \
  zstd stat realpath hostname date; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing host prerequisite: $cmd"
done

[ "$(uname -s)" = Linux ] || fail "Expected Linux; found $(uname -s)."
[ "$(uname -m)" = x86_64 ] || fail "Expected x86_64; found $(uname -m)."
[[ "$SOURCE_REF" != -* ]] || fail "Invalid source branch name: $SOURCE_REF"
git check-ref-format "refs/heads/$SOURCE_REF" >/dev/null 2>&1 || fail "Invalid source branch name: $SOURCE_REF"

if [ -L "$BUILDER_ROOT" ]; then
  fail "Refusing symlink builder root: $BUILDER_ROOT"
fi
mkdir -p "$BUILDER_ROOT"
BUILDER_ROOT=$(cd "$BUILDER_ROOT" && pwd -P)
FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail "Could not determine free space at $BUILDER_ROOT"

MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
[[ "$MEM_KB" =~ ^[0-9]+$ ]] || fail 'Could not determine system RAM.'
[ "$MEM_KB" -ge $((24 * 1024 * 1024)) ] || fail "Need at least 24 GiB RAM; found $((MEM_KB / 1024 / 1024)) GiB."

log "Builder root: $BUILDER_ROOT"
log "Available builder storage: $((FREE_KB / 1024 / 1024)) GiB"
log "Host RAM: $((MEM_KB / 1024 / 1024)) GiB"
log "Source branch: $SOURCE_REF"

# The local build uses the same root-owned loop-mount operations as Armbian's
# existing Docker .tmp compatibility path. Authenticate interactively once;
# sudo's timestamp is kept fresh while the long build is running.
sudo -v || fail 'sudo authorization is required for loop-device mounting.'
docker info >/dev/null 2>&1 || fail 'Docker daemon is unavailable to this user.'
sudo -n losetup -f >/dev/null 2>&1 || fail 'Could not reserve/check a free loop device.'
sudo -n mount --version >/dev/null 2>&1 || fail 'sudo mount is unavailable.'
sudo -n umount --version >/dev/null 2>&1 || fail 'sudo umount is unavailable.'

RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
if [ "$RESUME" -eq 1 ]; then
  RUN_ID=$RESUME_RUN_ID
  RUN_ATTEMPT=$RESUME_RUN_ATTEMPT
else
  RUN_ID="local-$RUN_STAMP-$BASHPID"
  RUN_ATTEMPT=1
fi
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mi50-headless-local.XXXXXX")
SUDO_KEEPALIVE_PID=
LOCK_DIR="$BUILDER_ROOT/.mi50-headless-build.lock"
LOCK_HELD=0
cleanup() {
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  fi
  if [ "$LOCK_HELD" -eq 1 ] && [ -f "$LOCK_DIR/pid" ] \
      && [ "$(cat "$LOCK_DIR/pid")" = "$BASHPID" ]; then
    rm -f -- "$LOCK_DIR/pid"
    rmdir -- "$LOCK_DIR" 2>/dev/null || true
  fi
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf -- "$WORK_DIR"
  fi
}
trap cleanup EXIT

api_get() {
  local api_path=$1 output=$2 token
  token=$(printenv GH_TOKEN 2>/dev/null || true)
  [ -n "$token" ] || token=$(printenv GITHUB_TOKEN 2>/dev/null || true)
  if [ -n "$token" ]; then
    curl --fail --silent --show-error --location --retry 5 --retry-delay 2 --retry-max-time 60 \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      -H "Authorization: Bearer $token" \
      "$API_BASE/$api_path" -o "$output"
  else
    curl --fail --silent --show-error --location --retry 5 --retry-delay 2 --retry-max-time 60 \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "$API_BASE/$api_path" -o "$output"
  fi
}

log 'Resolving the current source branch head from GitHub.'
SOURCE_LINE=$(git ls-remote "$REPO_URL" "refs/heads/$SOURCE_REF" | awk 'NR == 1 {print $1}')
[[ "$SOURCE_LINE" =~ ^[0-9a-f]{40}$ ]] || fail "Could not resolve refs/heads/$SOURCE_REF from $REPO_URL."
SOURCE_SHA=$SOURCE_LINE
BUILD_SOURCE_SHA=$(printenv MI50_BUILD_SOURCE_COMMIT 2>/dev/null || true)
[ -n "$BUILD_SOURCE_SHA" ] || BUILD_SOURCE_SHA=$SOURCE_SHA
[[ "$BUILD_SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "MI50_BUILD_SOURCE_COMMIT must be a full 40-character SHA: $BUILD_SOURCE_SHA"
SOURCE_DIR="$BUILDER_ROOT/source/mi50-arm-$SOURCE_SHA"
mkdir -p "$BUILDER_ROOT/source"

if [ -e "$SOURCE_DIR" ] || [ -L "$SOURCE_DIR" ]; then
  [ ! -L "$SOURCE_DIR" ] || fail "Refusing symlink source snapshot: $SOURCE_DIR"
  [ -d "$SOURCE_DIR/.git" ] || [ -f "$SOURCE_DIR/.git" ] || fail "Existing source snapshot is not a Git checkout: $SOURCE_DIR"
  [ "$(git -C "$SOURCE_DIR" remote get-url origin)" = "$REPO_URL" ] || fail "Existing source snapshot has an unexpected origin: $SOURCE_DIR"
  [ "$(git -C "$SOURCE_DIR" rev-parse HEAD)" = "$SOURCE_SHA" ] || fail "Existing source snapshot is not at $SOURCE_SHA."
  [ -z "$(git -C "$SOURCE_DIR" status --porcelain)" ] || fail "Existing source snapshot is dirty: $SOURCE_DIR"
  log "Reusing verified clean source snapshot $SOURCE_SHA."
else
  SOURCE_STAGE="$BUILDER_ROOT/source/.mi50-arm-$RUN_ID"
  if [ -e "$SOURCE_STAGE" ] || [ -L "$SOURCE_STAGE" ]; then
    fail "Temporary source path already exists: $SOURCE_STAGE"
  fi
  log "Cloning the exact source snapshot $SOURCE_SHA."
  git clone --filter=blob:none --depth 1 --single-branch --branch "$SOURCE_REF" --no-checkout "$REPO_URL" "$SOURCE_STAGE"
  CLONED_SHA=$(git -C "$SOURCE_STAGE" rev-parse "refs/remotes/origin/$SOURCE_REF")
  [ "$CLONED_SHA" = "$SOURCE_SHA" ] || fail "Branch $SOURCE_REF advanced during source fetch (resolved $SOURCE_SHA, cloned $CLONED_SHA); rerun to select one immutable head."
  git -C "$SOURCE_STAGE" checkout --detach "$SOURCE_SHA"
  [ "$(git -C "$SOURCE_STAGE" rev-parse HEAD)" = "$SOURCE_SHA" ] || fail 'Fetched source snapshot SHA mismatch.'
  [ -z "$(git -C "$SOURCE_STAGE" status --porcelain)" ] || fail 'Fetched source snapshot is not clean.'
  mv -- "$SOURCE_STAGE" "$SOURCE_DIR"
fi

REPO_ROOT=$SOURCE_DIR
source "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env"
for pin in "$MI50_ARMBIAN_FRAMEWORK_COMMIT" "$MI50_KERNEL_SOURCE_COMMIT" \
  "$MI50_UBOOT_COMMIT" "$MI50_RKBIN_COMMIT" \
  "$MI50_ARMBIAN_FIRMWARE_COMMIT" "$MI50_LINUX_FIRMWARE_COMMIT"; do
  [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || fail "Source pin is not a full immutable commit SHA: $pin"
done
[ "$MI50_UBOOT_REF" = "commit:$MI50_UBOOT_COMMIT" ] || fail 'U-Boot ref/commit mismatch.'
[ "$MI50_RKBIN_REF" = "commit:$MI50_RKBIN_COMMIT" ] || fail 'rkbin ref/commit mismatch.'
[ "$MI50_ARMBIAN_FIRMWARE_REF" = "commit:$MI50_ARMBIAN_FIRMWARE_COMMIT" ] || fail 'Armbian firmware ref/commit mismatch.'
[[ "$MI50_LINUX_FIRMWARE_REF" == tag:* ]] || fail 'Linux firmware ref must remain an explicit tag.'
PINS_SHA256=$(sha256sum "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env" | awk '{print $1}')

# Reuse an explicitly selected Armbian checkout only after validating its
# immutable framework pin, origin, tracked cleanliness and populated cache.
ARMBIAN_AREA="$BUILDER_ROOT/ArmbianOPi5P"
ARMBIAN_REUSE_ROOT=$(printenv MI50_ARMBIAN_BUILD_ROOT 2>/dev/null || true)
if [ -n "$ARMBIAN_REUSE_ROOT" ]; then
  [ ! -L "$ARMBIAN_AREA" ] || fail "Refusing symlink Armbian cache area: $ARMBIAN_AREA"
  [ -d "$ARMBIAN_AREA" ] || fail "Armbian cache area does not exist: $ARMBIAN_AREA"
  ARMBIAN_AREA=$(cd "$ARMBIAN_AREA" && pwd -P)
  [ ! -L "$ARMBIAN_REUSE_ROOT" ] || fail "Refusing symlink Armbian reuse root: $ARMBIAN_REUSE_ROOT"
  [ -d "$ARMBIAN_REUSE_ROOT" ] || fail "Requested Armbian reuse root does not exist: $ARMBIAN_REUSE_ROOT"
  ARMBIAN_REUSE_ROOT=$(cd "$ARMBIAN_REUSE_ROOT" && pwd -P)
  case "$ARMBIAN_REUSE_ROOT" in
    "$ARMBIAN_AREA"/build-mi50-bringup-*) ;;
    *) fail "Armbian reuse root must be an existing build-mi50-bringup-* checkout inside $ARMBIAN_AREA" ;;
  esac
  [ -d "$ARMBIAN_REUSE_ROOT/.git" ] || [ -f "$ARMBIAN_REUSE_ROOT/.git" ] \
    || fail "Armbian reuse root is not a Git checkout: $ARMBIAN_REUSE_ROOT"
  [ "$(git -C "$ARMBIAN_REUSE_ROOT" remote get-url origin)" = "https://github.com/armbian/build.git" ] \
    || fail "Armbian reuse root has an unexpected origin: $ARMBIAN_REUSE_ROOT"
  [ "$(git -C "$ARMBIAN_REUSE_ROOT" rev-parse HEAD)" = "$MI50_ARMBIAN_FRAMEWORK_COMMIT" ] \
    || fail "Armbian reuse root is not at the pinned framework commit $MI50_ARMBIAN_FRAMEWORK_COMMIT"
  [ -z "$(git -C "$ARMBIAN_REUSE_ROOT" status --porcelain --untracked-files=no)" ] \
    || fail "Tracked modifications exist in Armbian reuse root: $ARMBIAN_REUSE_ROOT"
  if [ -L "$ARMBIAN_REUSE_ROOT/cache" ] || [ ! -d "$ARMBIAN_REUSE_ROOT/cache" ]; then
    fail "Armbian reuse root has no real cache directory: $ARMBIAN_REUSE_ROOT/cache"
  fi
  [ -n "$(find "$ARMBIAN_REUSE_ROOT/cache" -mindepth 1 -maxdepth 1 -print -quit)" ] \
    || fail "Armbian reuse cache is empty: $ARMBIAN_REUSE_ROOT/cache"
  if [ -L "$ARMBIAN_REUSE_ROOT/output" ] || [ ! -d "$ARMBIAN_REUSE_ROOT/output" ]; then
    fail "Armbian reuse root has no real output directory: $ARMBIAN_REUSE_ROOT/output"
  fi
  [ ! -L "$ARMBIAN_REUSE_ROOT/.tmp" ] || fail "Refusing symlink Armbian .tmp path: $ARMBIAN_REUSE_ROOT/.tmp"
  if mountpoint -q "$ARMBIAN_REUSE_ROOT/.tmp"; then
    fail "Armbian .tmp is already mounted; inspect the previous build before reuse: $ARMBIAN_REUSE_ROOT/.tmp"
  fi
  export MI50_ARMBIAN_BUILD_ROOT="$ARMBIAN_REUSE_ROOT"
  MIN_FREE_GIB=80
  log "Verified reusable Armbian checkout: $ARMBIAN_REUSE_ROOT"
  log "Armbian framework pin: $MI50_ARMBIAN_FRAMEWORK_COMMIT"
  log "Existing output is not accepted as stage evidence; current patches must pass audits."
else
  MIN_FREE_GIB=120
  log "No explicit Armbian reuse checkout; using fresh-build storage threshold."
fi
FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail "Could not determine free space at $BUILDER_ROOT"
MIN_FREE_KB=$((MIN_FREE_GIB * 1024 * 1024))
[ "$FREE_KB" -ge "$MIN_FREE_KB" ] \
  || fail "Need at least $MIN_FREE_GIB GiB free at $BUILDER_ROOT; found $((FREE_KB / 1024 / 1024)) GiB."
log "Builder storage threshold: $MIN_FREE_GIB GiB."

log "Pulled mi50-arm source: $SOURCE_SHA"
log "MI50 platform source identity: $BUILD_SOURCE_SHA"
log "Armbian framework: $MI50_ARMBIAN_FRAMEWORK_COMMIT"
log "Linux kernel: $MI50_KERNEL_SOURCE_COMMIT"
log "Radxa U-Boot: $MI50_UBOOT_COMMIT"
log "Armbian rkbin: $MI50_RKBIN_COMMIT"
log "Armbian firmware: $MI50_ARMBIAN_FIRMWARE_COMMIT"
log "Linux firmware: $MI50_LINUX_FIRMWARE_REF ($MI50_LINUX_FIRMWARE_COMMIT)"
log "Source-pin manifest SHA-256: $PINS_SHA256"

# This image intentionally excludes ROCm. Standard CI already validates source
# contracts, ARM64 QEMU/KFD paths, the AMDGPU TTM patch compile, and the ARM64
# Resolute customizer. Require those exact results for the exact pulled commit.
BRANCH_QUERY=$(python3 -c 'import sys; from urllib.parse import quote; print(quote(sys.argv[1], safe=""))' "$SOURCE_REF")
api_get "actions/workflows/ci.yml/runs?branch=$BRANCH_QUERY&per_page=100" "$WORK_DIR/ci-runs.json"
python3 - "$WORK_DIR/ci-runs.json" "$SOURCE_SHA" "$SOURCE_REF" "$WORK_DIR/ci-run.json" <<'PY'
import json
from pathlib import Path
import sys

source = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
expected_sha, expected_branch, output = sys.argv[2], sys.argv[3], Path(sys.argv[4])
runs = source.get("workflow_runs", [])
matches = [
    run for run in runs
    if run.get("head_sha") == expected_sha
    and run.get("head_branch") == expected_branch
    and run.get("event") == "push"
]
if not matches:
    raise SystemExit(
        f"No push-triggered standard CI run was found for {expected_branch}@{expected_sha}. "
        "Wait for the branch's CI run, then run this script again."
    )
selected = max(matches, key=lambda run: (run.get("created_at", ""), run.get("run_number", 0)))
output.write_text(json.dumps(selected, indent=2) + "\n", encoding="utf-8")
print(f"Selected standard CI run {selected.get('id')} ({selected.get('status')}/{selected.get('conclusion')}).")
PY
CI_RUN_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$WORK_DIR/ci-run.json")
api_get "actions/runs/$CI_RUN_ID/jobs?per_page=100" "$WORK_DIR/ci-jobs.json"
python3 "$REPO_ROOT/scripts/verify-mi50-headless-ci-evidence.py" \
  --run-json "$WORK_DIR/ci-run.json" --jobs-json "$WORK_DIR/ci-jobs.json" \
  --expected-sha "$SOURCE_SHA" --expected-branch "$SOURCE_REF" \
  --output "$WORK_DIR/ci-evidence.json"

source "$REPO_ROOT/scripts/mi50-docker-storage.sh"
mi50_check_docker_storage "$BUILDER_ROOT" headless
[ -s /etc/machine-id ] || fail 'Persistent /etc/machine-id is required for cross-stage builder identity.'
BUILDER_NAME="local-$(hostname -s 2>/dev/null || hostname)"
CI_EVIDENCE_DIR="$BUILDER_ROOT/mi50-bringup-ci-evidence"
if [ "$RESUME" -eq 1 ]; then
  RUN_ROOT=$(realpath "$RESUME_RUN_DIR") || fail "Could not resolve resume run directory: $RESUME_RUN_DIR"
  EXPECTED_RUN_NAME="$RUN_ID-$RUN_ATTEMPT-$BUILD_SOURCE_SHA"
  [ "$(basename "$RUN_ROOT")" = "$EXPECTED_RUN_NAME" ] || fail "Resume run directory name must be $EXPECTED_RUN_NAME"
  case "$RUN_ROOT" in "$BUILDER_ROOT"/mi50-bringup-runs/"$EXPECTED_RUN_NAME") ;; *) fail 'Resume run directory must be inside this builder root'; esac
  [ -d "$RUN_ROOT/kernel" ] || fail 'Resume run has no retained kernel stage'
  [ -s "$RUN_ROOT/kernel/attestation.json" ] || fail 'Resume run has no kernel attestation'
  for stage in bootchain firmware image; do
    if [ -e "$RUN_ROOT/$stage" ] || [ -L "$RUN_ROOT/$stage" ]; then
      fail "Resume refuses existing $stage stage data; preserve and inspect it first"
    fi
  done
  CI_EVIDENCE_PATH="$CI_EVIDENCE_DIR/$RUN_ID-$SOURCE_SHA.json"
else
  RUN_ROOT="$BUILDER_ROOT/mi50-bringup-runs/$RUN_ID-$RUN_ATTEMPT-$SOURCE_SHA"
  CI_EVIDENCE_PATH="$CI_EVIDENCE_DIR/$RUN_ID.json"
fi
REPORT_DIR="$RUN_ROOT/image"

if [ "$RESUME" -eq 1 ]; then
  python3 "$REPO_ROOT/scripts/verify-mi50-bringup-stage-gates.py" \
    --run-dir "$RUN_ROOT" --stages kernel \
    --repo-commit "$BUILD_SOURCE_SHA" --armbian-commit "$MI50_ARMBIAN_FRAMEWORK_COMMIT" \
    --run-id "$RUN_ID" --run-attempt "$RUN_ATTEMPT" --runner-name "$BUILDER_NAME"
  log "Validated retained kernel attestation for resume run $RUN_ID/$RUN_ATTEMPT."
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  log 'Preflight passed. No Armbian component or image build was started.'
  log "Exact runner source: $SOURCE_SHA"
  log "Platform source identity: $BUILD_SOURCE_SHA"
  log "Standard CI evidence: $CI_RUN_ID (all required jobs passed)" 
  log "Builder storage: $((FREE_KB / 1024 / 1024)) GiB free"
  log "Docker storage: $DOCKER_ROOT"
  exit 0
fi

if ! mkdir -m 700 "$LOCK_DIR" 2>/dev/null; then
  fail "Another headless build may be active, or a stale lock needs inspection: $LOCK_DIR"
fi
LOCK_HELD=1
printf '%s' "$BASHPID" > "$LOCK_DIR/pid"

if [ "$RESUME" -eq 1 ]; then
  if [ ! -d "$RUN_ROOT" ] || [ -L "$RUN_ROOT" ]; then
    fail "Resume run directory is missing or symlinked: $RUN_ROOT"
  fi
else
  if [ -e "$RUN_ROOT" ] || [ -L "$RUN_ROOT" ]; then
    fail "Run directory already exists; refusing to overwrite: $RUN_ROOT"
  fi
fi
if [ -e "$CI_EVIDENCE_PATH" ] || [ -L "$CI_EVIDENCE_PATH" ]; then
  fail "CI evidence path already exists: $CI_EVIDENCE_PATH"
fi
mkdir -p "$CI_EVIDENCE_DIR"
cp -- "$WORK_DIR/ci-evidence.json" "$CI_EVIDENCE_PATH"

sudo_keepalive() {
  while kill -0 "$1" 2>/dev/null; do
    sudo -n -v 2>/dev/null || true
    sleep 60
  done
}
sudo_keepalive "$$" &
SUDO_KEEPALIVE_PID=$!

export MI50_BUILDER_ROOT="$BUILDER_ROOT"
export MI50_BRINGUP_RUN_DIR="$RUN_ROOT"
export MI50_BRINGUP_REPORT_DIR="$REPORT_DIR"
export MI50_RUNNER_NAME="$BUILDER_NAME"
export MI50_CI_EVIDENCE_PATH="$CI_EVIDENCE_PATH"
export GITHUB_SHA="$SOURCE_SHA"
export GITHUB_RUN_ID="$RUN_ID"
export GITHUB_RUN_ATTEMPT="$RUN_ATTEMPT"
export MI50_BUILD_SOURCE_COMMIT="$BUILD_SOURCE_SHA"

log "Starting one-shot local build $RUN_ID."
log "Builder identity: $BUILDER_NAME (machine ID is recorded only as a SHA-256 fingerprint)."
log "Free-CI evidence: $CI_EVIDENCE_PATH"
if [ "$RESUME" -eq 1 ]; then
  log 'Stage 1/4: reusing the previously built and attested Linux kernel artifact.'
  python3 "$REPO_ROOT/scripts/verify-mi50-bringup-stage-gates.py" \
    --run-dir "$RUN_ROOT" --stages kernel \
    --repo-commit "$BUILD_SOURCE_SHA" --armbian-commit "$MI50_ARMBIAN_FRAMEWORK_COMMIT" \
    --run-id "$RUN_ID" --run-attempt "$RUN_ATTEMPT" --runner-name "$BUILDER_NAME"
else
  log 'Stage 1/4: build and audit the Linux kernel artifact.'
  bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-component.sh" kernel
fi
log 'Stage 2/4: build and audit the RK3588 U-Boot/rkbin boot chain.'
bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-component.sh" bootchain
log 'Stage 3/4: build and audit Armbian and Linux firmware.'
bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-component.sh" firmware
log 'Stage 4/4: assemble and audit the headless Resolute image.'
bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-image.sh" image

log 'All four local build and audit stages completed.'
log "Image report: $REPORT_DIR"
log "Stage attestations and logs: $RUN_ROOT"
log "Armbian work/cache: $BUILDER_ROOT/ArmbianOPi5P"
log 'No release, public upload or external image transfer was performed.'
