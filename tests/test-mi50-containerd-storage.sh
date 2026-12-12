#!/usr/bin/env bash
set -u
set -o pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
mkdir -p "$BIN" "$TMP/builder" "$TMP/docker-data" "$TMP/containerd-root"

cat > "$BIN/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$TEST_DOCKER_ROOT"
SH
cat > "$BIN/sudo" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = -n ] && shift
exec "$@"
SH
cat > "$BIN/stat" <<'SH'
#!/usr/bin/env bash
case "${@: -1}" in
  "$TEST_BUILDER_ROOT") printf '101\n' ;;
  "$TEST_DOCKER_ROOT") printf '202\n' ;;
  "$TEST_CONTAINERD_ROOT") printf '303\n' ;;
  *) printf '999\n' ;;
esac
SH
cat > "$BIN/df" <<'SH'
#!/usr/bin/env bash
case "${@: -1}" in
  "$TEST_DOCKER_ROOT") available=$TEST_DOCKER_FREE_KB ;;
  "$TEST_CONTAINERD_ROOT") available=$TEST_CONTAINERD_FREE_KB ;;
  *) available=99999999 ;;
esac
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 100000000 1000 %s 1%% %s\n' "$available" "${@: -1}"
SH
chmod +x "$BIN"/*

export PATH="$BIN:$PATH"
export TEST_BUILDER_ROOT="$TMP/builder"
export TEST_DOCKER_ROOT="$TMP/docker-data"
export TEST_CONTAINERD_ROOT="$TMP/containerd-root"
export TEST_DOCKER_FREE_KB=12000000
export TEST_CONTAINERD_FREE_KB=60000000
FREE_KB=120000000
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
log() { :; }
source "$ROOT/scripts/mi50-docker-storage.sh"

# The containerd store may be non-searchable to the build user; this helper
# must inspect capacity without changing into the daemon-owned directory.
cd() { return 97; }
MI50_CONTAINERD_ROOT=$TEST_CONTAINERD_ROOT
mi50_check_docker_storage "$TEST_BUILDER_ROOT" image
unset -f cd
[ "$DOCKER_ROOT" = "$TEST_DOCKER_ROOT" ] || fail 'DockerRootDir was not retained.'
[ "$DOCKER_FREE_KB" = "$TEST_CONTAINERD_FREE_KB" ] || fail 'Primary free-space result is not from containerd storage.'
printf 'PASS: external containerd root carries image/snapshot capacity; Docker metadata root is checked separately.\n'

TEST_CONTAINERD_FREE_KB=40000000
if (mi50_check_docker_storage "$TEST_BUILDER_ROOT" image) 2>/dev/null; then
  fail 'Image mode accepted less than 50 GiB on the external containerd root.'
fi
TEST_CONTAINERD_FREE_KB=60000000
TEST_DOCKER_FREE_KB=9000000
if (mi50_check_docker_storage "$TEST_BUILDER_ROOT" image) 2>/dev/null; then
  fail 'Image mode accepted less than 10 GiB on a separate Docker metadata root.'
fi
TEST_DOCKER_FREE_KB=12000000
unset MI50_CONTAINERD_ROOT
TEST_DOCKER_FREE_KB=40000000
if (mi50_check_docker_storage "$TEST_BUILDER_ROOT" image) 2>/dev/null; then
  fail 'Image mode accepted less than 50 GiB on Docker storage without an external containerd root.'
fi
printf 'PASS: external-store and default-store capacity thresholds fail closed.\n'
