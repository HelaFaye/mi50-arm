#!/usr/bin/env bash
# One-shot local build of the headless MI50 bring-up image.
#
# Runs the same four stages as the manual "MI50 headless bring-up image"
# workflow (kernel, bootchain, firmware, image), in order, on this machine,
# without a self-hosted runner. Each stage keeps its own audit and gate; a
# later stage refuses to start unless every earlier gate passed for this run.
#
#   sudo -v
#   MI50_BUILDER_ROOT=/path/to/builder ./scripts/run-mi50-bringup-image-local.sh --check-only
#   MI50_BUILDER_ROOT=/path/to/builder ./scripts/run-mi50-bringup-image-local.sh
#
# Requirements: a clean, committed mi50-arm checkout; Docker usable by this
# user; sudo authorization refreshed with `sudo -v` (the stages use `sudo -n`
# for the loop-mounted Armbian scratch space; a keepalive renews it without
# prompting or storing credentials); 50 GiB free on the builder filesystem.
# Nothing is flashed: the result is an image file plus its audit reports.
set -Eeuo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
log() { printf '[mi50-bringup-local] %s\n' "$*"; }
fail() { printf '[mi50-bringup-local] ERROR: %s\n' "$*" >&2; exit 1; }

CHECK_ONLY=0
case "${1:-}" in
  '') ;;
  --check-only) CHECK_ONLY=1 ;;
  -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
  *) fail "Unknown argument: $1 (use --check-only or no argument)" ;;
esac

[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ] || fail 'mi50-arm checkout must be clean and committed'
GIT_SHA=$(git -C "$REPO_ROOT" rev-parse HEAD)
GIT_BRANCH=$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD)

BUILDER_ROOT=${MI50_BUILDER_ROOT:-$HOME/mi50-builder}
mkdir -p "$BUILDER_ROOT"
BUILDER_ROOT=$(cd "$BUILDER_ROOT" && pwd -P)
FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[[ "$FREE_KB" =~ ^[0-9]+$ ]] || fail 'Could not determine free space on the build filesystem.'
[ "$FREE_KB" -ge $((50 * 1024 * 1024)) ] || fail "Need at least 50 GiB free at $BUILDER_ROOT; found $((FREE_KB / 1024 / 1024)) GiB"
MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
[ -s /etc/machine-id ] || fail 'Persistent /etc/machine-id is required to bind the stages to one machine'
command -v docker >/dev/null 2>&1 || fail 'docker is not installed'
docker info >/dev/null 2>&1 || fail 'Docker daemon is unavailable to this user'
sudo -n true 2>/dev/null || fail 'Refresh sudo authorization first: sudo -v'

log "Repository: $REPO_ROOT ($GIT_BRANCH @ ${GIT_SHA:0:12})"
log "Build storage: $BUILDER_ROOT ($((FREE_KB / 1024 / 1024)) GiB free)"
log "Host RAM: $((MEM_KB / 1024 / 1024)) GiB"
if [ "$CHECK_ONLY" -eq 1 ]; then
  log 'Preflight passed. No build was started.'
  exit 0
fi

sudo_keepalive() {
  while kill -0 "$1" 2>/dev/null; do
    sudo -n -v 2>/dev/null || true
    sleep 60
  done
}
sudo_keepalive "$$" &
SUDO_KEEPALIVE_PID=$!
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT

RUN_ID="local-$(date -u +%Y%m%dT%H%M%SZ)-$$"
export MI50_BUILDER_ROOT="$BUILDER_ROOT"
export GITHUB_SHA="$GIT_SHA"
export GITHUB_RUN_ID="$RUN_ID"
export GITHUB_RUN_ATTEMPT=1
export MI50_RUNNER_NAME=${MI50_RUNNER_NAME:-local}
export MI50_BRINGUP_RUN_DIR="$BUILDER_ROOT/mi50-bringup-runs/$RUN_ID-1-$GIT_SHA"
log "Run directory: $MI50_BRINGUP_RUN_DIR"

for stage in kernel bootchain firmware; do
  log "Stage $stage: build and audit."
  bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-component.sh" "$stage"
done
log 'Stage image: verify all component gates, then build and audit the image.'
MI50_BRINGUP_REPORT_DIR="$MI50_BRINGUP_RUN_DIR/image" \
  bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-image.sh" image
log "Done. Image manifest and audit reports: $MI50_BRINGUP_RUN_DIR/image"
