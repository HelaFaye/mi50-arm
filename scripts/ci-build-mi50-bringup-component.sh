#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[mi50-bringup-component] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[mi50-bringup-component] %s\n' "$*"; }

STAGE=$1
case "$STAGE" in
  kernel|bootchain|firmware) ;;
  *) fail 'Usage: ci-build-mi50-bringup-component.sh kernel|bootchain|firmware' ;;
esac

REPO_ROOT=$(git -C "$(dirname -- "$0")/.." rev-parse --show-toplevel)
REPO_SHA=$(git -C "$REPO_ROOT" rev-parse HEAD)
BUILD_SOURCE_SHA=$(printenv MI50_BUILD_SOURCE_COMMIT 2>/dev/null || true)
[ -n "$BUILD_SOURCE_SHA" ] || BUILD_SOURCE_SHA=$REPO_SHA
[[ "$BUILD_SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "MI50_BUILD_SOURCE_COMMIT must be a full 40-character SHA: $BUILD_SOURCE_SHA"
[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ] || fail 'mi50-arm checkout must be clean and committed'
EXPECTED_SHA=$(printenv GITHUB_SHA 2>/dev/null || true)
[ -n "$EXPECTED_SHA" ] || EXPECTED_SHA=$REPO_SHA
[ "$EXPECTED_SHA" = "$REPO_SHA" ] || fail "Checked-out MI50 source does not match GITHUB_SHA: $EXPECTED_SHA"

source "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env"
ARMBIAN_REF=$MI50_ARMBIAN_FRAMEWORK_COMMIT
RUN_ID=$(printenv GITHUB_RUN_ID 2>/dev/null || true)
[ -n "$RUN_ID" ] || RUN_ID=manual
RUN_ATTEMPT=$(printenv GITHUB_RUN_ATTEMPT 2>/dev/null || true)
[ -n "$RUN_ATTEMPT" ] || RUN_ATTEMPT=1
RUNNER_NAME=$(printenv MI50_RUNNER_NAME 2>/dev/null || printenv RUNNER_NAME 2>/dev/null || true)
[ -n "$RUNNER_NAME" ] || fail 'MI50_RUNNER_NAME must identify the local builder or CI runner'
MACHINE_ID=$(cat /etc/machine-id 2>/dev/null || true)
[ -n "$MACHINE_ID" ] || fail 'Persistent /etc/machine-id is required to bind stages to one runner'
RUNNER_FINGERPRINT=$(printf '%s' "$MACHINE_ID" | sha256sum | awk '{print $1}')
PINS_FILE="$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env"
PINS_SHA256=$(sha256sum "$PINS_FILE" | awk '{print $1}')

BUILDER_ROOT=$(printenv MI50_BUILDER_ROOT 2>/dev/null || true)
[ -n "$BUILDER_ROOT" ] || BUILDER_ROOT=/mnt/mi50-builder
RUN_ROOT=$(printenv MI50_BRINGUP_RUN_DIR 2>/dev/null || true)
[ -n "$RUN_ROOT" ] || RUN_ROOT="$BUILDER_ROOT/mi50-bringup-runs/$RUN_ID-$RUN_ATTEMPT-$REPO_SHA"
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
TMP_DISK="$AREA/mi50-bringup-tmp-$RUN_ID-$RUN_ATTEMPT.ext4"
STAGE_DIR="$RUN_ROOT/$STAGE"

[ -d "$BUILDER_ROOT" ] || fail "Builder root does not exist: $BUILDER_ROOT"
[ -w "$BUILDER_ROOT" ] || fail "Builder root is not writable: $BUILDER_ROOT"
[ ! -L "$RUN_ROOT" ] || fail "Refusing symlink as run directory: $RUN_ROOT"
if [ "$STAGE" = kernel ]; then
  if [ -e "$RUN_ROOT" ]; then
    [ -d "$RUN_ROOT" ] || fail "Run path is not a directory: $RUN_ROOT"
    [ -z "$(find "$RUN_ROOT" -mindepth 1 -maxdepth 1 -print -quit)" ] || fail "Run directory already contains data: $RUN_ROOT"
  else
    mkdir -p "$RUN_ROOT"
  fi
else
  [ -d "$RUN_ROOT" ] || fail "Run context is missing: $RUN_ROOT"
fi
if [ -e "$STAGE_DIR" ] || [ -L "$STAGE_DIR" ]; then
  fail "Stage directory already exists; do not overwrite: $STAGE_DIR"
fi
mkdir -p "$STAGE_DIR"

case "$STAGE" in
  bootchain) REQUIRED_STAGES=kernel ;;
  firmware) REQUIRED_STAGES=kernel,bootchain ;;
  *) REQUIRED_STAGES='' ;;
esac
if [ -n "$REQUIRED_STAGES" ]; then
  python3 "$REPO_ROOT/scripts/verify-mi50-bringup-stage-gates.py" \
    --run-dir "$RUN_ROOT" --stages "$REQUIRED_STAGES" \
    --repo-commit "$BUILD_SOURCE_SHA" --armbian-commit "$ARMBIAN_REF" \
    --run-id "$RUN_ID" --run-attempt "$RUN_ATTEMPT" --runner-name "$RUNNER_NAME"
fi

FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail "Could not determine free space at $BUILDER_ROOT"
MIN_FREE_KB=$((20 * 1024 * 1024))
[ "$STAGE" != kernel ] || MIN_FREE_KB=$((50 * 1024 * 1024))
[ "$FREE_KB" -ge "$MIN_FREE_KB" ] || fail "Component stage needs at least $((MIN_FREE_KB / 1024 / 1024)) GiB free; found $((FREE_KB / 1024 / 1024)) GiB"
MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
[[ "$MEM_KB" =~ ^[0-9]+$ ]] || fail 'Could not determine available RAM'
[ "$MEM_KB" -ge $((8 * 1024 * 1024)) ] || fail 'Armbian component build requires at least 8 GiB RAM'
BUILD_THREADS=$(printenv MI50_BUILD_THREADS 2>/dev/null || true)
[ -n "$BUILD_THREADS" ] || BUILD_THREADS=6
[[ "$BUILD_THREADS" =~ ^[0-9]+$ ]] || fail "MI50_BUILD_THREADS must be an integer of at least 6; found $BUILD_THREADS"
[ "$BUILD_THREADS" -ge 6 ] || fail "MI50_BUILD_THREADS must be at least 6; found $BUILD_THREADS"
AVAILABLE_THREADS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
[[ "$AVAILABLE_THREADS" =~ ^[0-9]+$ ]] || fail 'Could not determine the available logical CPU count'
[ "$AVAILABLE_THREADS" -ge "$BUILD_THREADS" ] || fail "Requested $BUILD_THREADS build threads but only $AVAILABLE_THREADS logical CPUs are online"
[ "$(uname -m)" = x86_64 ] || fail "Image-builder runner must be x86_64; found $(uname -m)"
for cmd in git python3 sha256sum df awk getconf docker sudo losetup mount umount mountpoint mkfs.ext4 truncate findmnt find sed sort cut tee; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing component-builder prerequisite: $cmd"
done
log "Armbian build parallelism: $BUILD_THREADS threads ($AVAILABLE_THREADS logical CPUs online)."
docker info >/dev/null 2>&1 || fail 'Docker daemon is unavailable to the runner user'
sudo -n losetup -f >/dev/null 2>&1 || fail 'Passwordless sudo is required for Armbian scratch storage'
sudo -n mount --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for Armbian scratch storage'
sudo -n umount --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for Armbian scratch cleanup'

mkdir -p "$AREA"
if [ -L "$CLEAN" ]; then
  fail "Refusing symlink as Armbian checkout: $CLEAN"
elif [ -e "$CLEAN" ]; then
  [ -d "$CLEAN/.git" ] || [ -f "$CLEAN/.git" ] || fail "Existing Armbian path is not a Git checkout: $CLEAN"
  [ "$(git -C "$CLEAN" remote get-url origin)" = 'https://github.com/armbian/build.git' ] || fail "Unexpected Armbian origin URL in $CLEAN"
  if ! git -C "$CLEAN" diff --quiet || ! git -C "$CLEAN" diff --cached --quiet; then
    fail "Tracked modifications exist in Armbian checkout: $CLEAN"
  fi
else
  log "Cloning isolated Armbian checkout: $CLEAN"
  git clone --filter=blob:none --no-checkout https://github.com/armbian/build.git "$CLEAN"
fi

git -C "$CLEAN" fetch --depth 1 origin "$ARMBIAN_REF"
git -C "$CLEAN" checkout --detach FETCH_HEAD
[ "$(git -C "$CLEAN" rev-parse HEAD)" = "$ARMBIAN_REF" ] || fail 'Armbian checkout does not match the immutable framework pin'
[ -z "$(git -C "$CLEAN" status --porcelain --untracked-files=no)" ] || fail 'Pinned Armbian checkout has tracked modifications'

log 'Preparing the staged MI50 headless profile and immutable source overrides.'
MI50_REPO="$REPO_ROOT" MI50_CLEAN_BUILD="$CLEAN" MI50_ARMBIAN_REF="$ARMBIAN_REF" \
  bash "$REPO_ROOT/scripts/prepare-mi50-bringup-image.sh"

RKBIN_PATCH="$REPO_ROOT/armbian/patches/0002-armbian-rkbin-explicit-commit-ref.patch"
TMP_PATCH="$REPO_ROOT/armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"
[ -s "$RKBIN_PATCH" ] || fail "Missing immutable rkbin source patch: $RKBIN_PATCH"
[ -s "$TMP_PATCH" ] || fail "Missing Docker .tmp compatibility patch: $TMP_PATCH"
git -C "$CLEAN" apply --check "$RKBIN_PATCH" || fail 'Pinned rkbin source patch does not apply to the pinned Armbian framework'
git -C "$CLEAN" apply --check "$TMP_PATCH" || fail 'Docker .tmp patch does not apply to the pinned Armbian framework'

TMP_MOUNTED=0
RKBIN_PATCH_APPLIED=0
TMP_PATCH_APPLIED=0
cleanup() {
  rc=$?
  trap - EXIT
  if [ "$TMP_MOUNTED" -eq 1 ] && mountpoint -q "$TMP_PATH"; then
    sudo -n umount "$TMP_PATH" || rc=1
  fi
  if [ "$TMP_MOUNTED" -eq 1 ] && ! mountpoint -q "$TMP_PATH"; then
    TMP_MOUNTED=0
  fi
  if [ "$TMP_MOUNTED" -eq 0 ] && [ -f "$TMP_DISK" ] \
      && ! grep -q . < <(sudo -n losetup -j "$TMP_DISK" 2>/dev/null); then
    rm -f -- "$TMP_DISK" || rc=1
  fi
  if [ "$TMP_MOUNTED" -eq 0 ] && [ "$TMP_PATCH_APPLIED" -eq 1 ]; then
    if git -C "$CLEAN" apply --reverse --check "$TMP_PATCH" >/dev/null 2>&1; then
      git -C "$CLEAN" apply --reverse "$TMP_PATCH" || rc=1
      TMP_PATCH_APPLIED=0
    else
      printf '[mi50-bringup-component] WARNING: refusing to reverse a changed Docker .tmp patch\n' >&2
      rc=1
    fi
  fi
  if [ "$TMP_MOUNTED" -eq 0 ] && [ "$RKBIN_PATCH_APPLIED" -eq 1 ]; then
    if git -C "$CLEAN" apply --reverse --check "$RKBIN_PATCH" >/dev/null 2>&1; then
      git -C "$CLEAN" apply --reverse "$RKBIN_PATCH" || rc=1
      RKBIN_PATCH_APPLIED=0
    else
      printf '[mi50-bringup-component] WARNING: refusing to reverse a changed rkbin source patch\n' >&2
      rc=1
    fi
  fi
  exit "$rc"
}
trap cleanup EXIT

git -C "$CLEAN" apply "$RKBIN_PATCH"
RKBIN_PATCH_APPLIED=1
git -C "$CLEAN" apply "$TMP_PATCH"
TMP_PATCH_APPLIED=1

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
TMP_MOUNTED=1
sudo -n chmod 1777 "$TMP_PATH"
tmp_options=$(findmnt -T "$TMP_PATH" --output OPTIONS --raw --notruncate --noheadings)
case "$tmp_options" in
  *nodev*|*noexec*) fail "Armbian .tmp mount lacks dev+exec: $tmp_options" ;;
esac
free_loop=$(sudo -n losetup -f) || fail 'Could not create a free loop device before starting Armbian Docker'
[ -b "$free_loop" ] || fail "Loop device has no host node: $free_loop"

LOG_MARKER="$STAGE_DIR/build-start.marker"
: > "$LOG_MARKER"
case "$STAGE" in
  kernel)
    (
      cd "$CLEAN"
      CPUTHREADS="$BUILD_THREADS" ./compile.sh kernel BOARD=orangepi5-plus BRANCH=current RELEASE=resolute \
        ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF" \
        BUILD_MINIMAL=yes BUILD_DESKTOP=no KERNEL_CONFIGURE=no ENABLE_EXTENSIONS=mi50-amdgpu \
        PREFER_DOCKER=yes
    ) 2>&1 | tee "$STAGE_DIR/command.log"
    ;;
  bootchain)
    (
      cd "$CLEAN"
      CPUTHREADS="$BUILD_THREADS" ./compile.sh uboot BOARD=orangepi5-plus BRANCH=current RELEASE=resolute \
        ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF" \
        BUILD_MINIMAL=yes BUILD_DESKTOP=no ENABLE_EXTENSIONS=mi50-amdgpu PREFER_DOCKER=yes
    ) 2>&1 | tee "$STAGE_DIR/command.log"
    ;;
  firmware)
    (
      cd "$CLEAN"
      CPUTHREADS="$BUILD_THREADS" ./compile.sh firmware-full \
        ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF" \
        MAINLINE_FIRMWARE_BRANCH="$MI50_LINUX_FIRMWARE_REF" PREFER_DOCKER=yes
    ) 2>&1 | tee "$STAGE_DIR/command.log"
    ;;
esac

BUILD_LOG=$(find "$CLEAN/output/logs" -maxdepth 1 -type f -name '*.log.ans' -newer "$LOG_MARKER" \
  -printf '%T@ %p\n' 2>/dev/null | sort -nr | sed -n '1p' | cut -d ' ' -f 2-)
if [ -z "$BUILD_LOG" ] || [ ! -f "$BUILD_LOG" ]; then
  fail "No fresh Armbian build log was produced for $STAGE"
fi
sed 's/\x1b\[[0-9;]*m//g' "$BUILD_LOG" > "$STAGE_DIR/armbian-build.log"
cp -- "$BUILD_LOG" "$STAGE_DIR/armbian-build.log.ans"

sudo -n umount "$TMP_PATH"
TMP_MOUNTED=0
if git -C "$CLEAN" apply --reverse --check "$TMP_PATCH" >/dev/null 2>&1; then
  git -C "$CLEAN" apply --reverse "$TMP_PATCH"
  TMP_PATCH_APPLIED=0
else
  fail 'Docker .tmp source no longer matches the reversible patch'
fi
if git -C "$CLEAN" apply --reverse --check "$RKBIN_PATCH" >/dev/null 2>&1; then
  git -C "$CLEAN" apply --reverse "$RKBIN_PATCH"
  RKBIN_PATCH_APPLIED=0
else
  fail 'rkbin source extension no longer matches the reversible patch'
fi
trap - EXIT
if [ -f "$TMP_DISK" ] && ! grep -q . < <(sudo -n losetup -j "$TMP_DISK" 2>/dev/null); then
  rm -f -- "$TMP_DISK"
fi

log "Auditing the independently built $STAGE component."
python3 "$REPO_ROOT/scripts/audit-mi50-bringup-component.py" \
  --stage "$STAGE" --repo-root "$REPO_ROOT" --build-root "$CLEAN" \
  --build-log "$STAGE_DIR/armbian-build.log" --command-log "$STAGE_DIR/command.log" \
  --report "$STAGE_DIR/audit.json" --build-threads "$BUILD_THREADS" \
  --repo-commit "$BUILD_SOURCE_SHA" --builder-commit "$REPO_SHA" --run-id "$RUN_ID"

export MI50_STAGE="$STAGE" MI50_STAGE_DIR="$STAGE_DIR" MI50_RUN_ROOT="$RUN_ROOT"
export MI50_RUN_ID="$RUN_ID" MI50_RUN_ATTEMPT="$RUN_ATTEMPT"
export MI50_REPO_SHA="$BUILD_SOURCE_SHA" MI50_BUILDER_COMMIT="$REPO_SHA" MI50_ARMBIAN_REF="$ARMBIAN_REF"
export MI50_RUNNER_NAME="$RUNNER_NAME" MI50_RUNNER_FINGERPRINT="$RUNNER_FINGERPRINT"
export MI50_PINS_SHA256="$PINS_SHA256" MI50_BUILD_THREADS="$BUILD_THREADS"
python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path

stage_dir = Path(os.environ["MI50_STAGE_DIR"])
report_path = stage_dir / "audit.json"
report = json.loads(report_path.read_text(encoding="utf-8"))
if report.get("component_status") != "PASS":
    raise SystemExit("component audit did not pass; refusing to attest this stage")
auditor_commit = report.get("details", {}).get("auditor_commit")
if not isinstance(auditor_commit, str) or len(auditor_commit) != 40 or any(ch not in "0123456789abcdef" for ch in auditor_commit):
    raise SystemExit("component audit does not record a valid auditor commit")

def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()

artifact_records = []
for item in report.get("artifacts", []):
    path = Path(item["path"])
    if not path.is_file():
        raise SystemExit(f"audited artifact disappeared: {path}")
    actual = digest(path)
    if actual != item.get("sha256") or path.stat().st_size != item.get("size_bytes"):
        raise SystemExit(f"audited artifact changed after audit: {path}")
    artifact_records.append({
        "kind": item["kind"],
        "path": str(path.resolve()),
        "filename": path.name,
        "size_bytes": path.stat().st_size,
        "sha256": actual,
    })

build_log = stage_dir / "armbian-build.log"
attestation = {
    "schema": "mi50-bringup-stage-attestation-v1",
    "stage": os.environ["MI50_STAGE"],
    "status": "PASS",
    "run_id": os.environ["MI50_RUN_ID"],
    "run_attempt": os.environ["MI50_RUN_ATTEMPT"],
    "runner_name": os.environ["MI50_RUNNER_NAME"],
    "runner_fingerprint_sha256": os.environ["MI50_RUNNER_FINGERPRINT"],
    "mi50_arm_commit": os.environ["MI50_REPO_SHA"],
    "builder_commit": os.environ["MI50_BUILDER_COMMIT"],
    "auditor_commit": auditor_commit,
    "armbian_commit": os.environ["MI50_ARMBIAN_REF"],
    "source_pins_sha256": os.environ["MI50_PINS_SHA256"],
    "build_threads": int(os.environ["MI50_BUILD_THREADS"]),
    "audit_report": str(report_path.resolve()),
    "audit_report_sha256": digest(report_path),
    "build_log": str(build_log.resolve()),
    "build_log_sha256": digest(build_log),
    "artifacts": artifact_records,
}
(stage_dir / "attestation.json").write_text(json.dumps(attestation, indent=2) + "\n", encoding="utf-8")
print(json.dumps({"stage": attestation["stage"], "status": "PASS", "build_threads": attestation["build_threads"], "artifacts": artifact_records}, indent=2))
PY

log "PASS: $STAGE build and component audit are attested at $STAGE_DIR"
