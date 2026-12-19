#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$ROOT/scripts/mi50-downstream-layer.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

expect_rejected() {
  local description=$1
  if mi50_validate_downstream_layer >/dev/null 2>&1; then
    fail "accepted invalid downstream configuration: $description"
  fi
}

unset MI50_DOWNSTREAM_ID MI50_DOWNSTREAM_ROOT MI50_DOWNSTREAM_REPOSITORY
unset MI50_DOWNSTREAM_COMMIT MI50_DOWNSTREAM_HOOK_PATH MI50_DOWNSTREAM_HOOK_SHA256
mi50_validate_downstream_layer
[[ "$MI50_DOWNSTREAM_ENABLED" == 0 ]] || fail "core-only mode not selected"

TEMP=$(mktemp -d)
trap 'rm -rf -- "$TEMP"' EXIT
CHECKOUT="$TEMP/vexrock"
mkdir -p "$CHECKOUT/scripts"
git init -q "$CHECKOUT"
git -C "$CHECKOUT" config user.name "MI50 CI"
git -C "$CHECKOUT" config user.email "mi50-ci@example.invalid"
git -C "$CHECKOUT" remote add origin "https://github.com/HelaFaye/OrangePi5P-Gaming-Armbian.git"

HOOK="$CHECKOUT/scripts/vexrock-customize-image.sh"
cat > "$HOOK" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
RELEASE=${1:-}
LINUXFAMILY=${2:-}
BOARD=${3:-}
BUILD_DESKTOP=${4:-}
[[ "$RELEASE" == resolute ]]
[[ "$BOARD" == orangepi5-plus ]]
HOOK
git -C "$CHECKOUT" add scripts/vexrock-customize-image.sh
git -C "$CHECKOUT" commit -qm "fixture VexRock image customizer"
COMMIT=$(git -C "$CHECKOUT" rev-parse HEAD)
HASH=$(sha256sum "$HOOK" | awk '{print $1}')

export MI50_DOWNSTREAM_ID=vexrock
export MI50_DOWNSTREAM_ROOT="$CHECKOUT"
export MI50_DOWNSTREAM_REPOSITORY="https://github.com/HelaFaye/OrangePi5P-Gaming-Armbian.git"
export MI50_DOWNSTREAM_COMMIT="$COMMIT"
export MI50_DOWNSTREAM_HOOK_PATH="scripts/vexrock-customize-image.sh"
export MI50_DOWNSTREAM_HOOK_SHA256="$HASH"

mi50_validate_downstream_layer
[[ "$MI50_DOWNSTREAM_ENABLED" == 1 ]] || fail "valid downstream layer was not enabled"
[[ "$MI50_DOWNSTREAM_ROOT_RESOLVED" == "$CHECKOUT" ]] || fail "downstream root was not canonicalized"
[[ "$MI50_DOWNSTREAM_HOOK_ABS" == "$HOOK" ]] || fail "downstream hook path was not resolved"

MI50_DOWNSTREAM_COMMIT=0000000000000000000000000000000000000000
expect_rejected "commit mismatch"
MI50_DOWNSTREAM_COMMIT="$COMMIT"

MI50_DOWNSTREAM_HOOK_SHA256=$(printf '%064d' 0)
expect_rejected "hook digest mismatch"
MI50_DOWNSTREAM_HOOK_SHA256="$HASH"

MI50_DOWNSTREAM_HOOK_PATH="../outside.sh"
expect_rejected "path traversal"
MI50_DOWNSTREAM_HOOK_PATH="scripts/vexrock-customize-image.sh"

MI50_DOWNSTREAM_REPOSITORY="https://github.com/other/project.git"
expect_rejected "origin mismatch"
MI50_DOWNSTREAM_REPOSITORY="https://github.com/HelaFaye/OrangePi5P-Gaming-Armbian.git"

printf 'untracked modification\n' > "$CHECKOUT/untracked.txt"
expect_rejected "dirty checkout"
rm "$CHECKOUT/untracked.txt"

printf '#!/usr/bin/env bash\nthis is not valid bash (\n' > "$HOOK"
git -C "$CHECKOUT" add "$HOOK"
git -C "$CHECKOUT" commit -qm "fixture invalid customizer"
MI50_DOWNSTREAM_COMMIT=$(git -C "$CHECKOUT" rev-parse HEAD)
MI50_DOWNSTREAM_HOOK_SHA256=$(sha256sum "$HOOK" | awk '{print $1}')
expect_rejected "invalid Bash hook"

printf 'PASS: optional core-only mode and pinned downstream customizer validation'
printf '\nPASS: commit, origin, clean tree, tracked path, content hash, and Bash syntax guards'
