#!/usr/bin/env bash
# Fixture test for the notice bundle's Armbian kernel-source lookup.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
# shellcheck source=scripts/mi50-kernel-source.sh
source "$ROOT/scripts/mi50-kernel-source.sh"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# Bare repository plus a linked worktree, as Armbian lays out cache/sources.
git init -q "$TMP/bare"
(
  cd "$TMP/bare"
  printf 'GPL-2.0 base text\n' > COPYING
  mkdir -p LICENSES/preferred
  printf 'GPL-2.0\n' > LICENSES/preferred/GPL-2.0
  git add -A && git commit -qm base
)
BASE=$(git -C "$TMP/bare" rev-parse HEAD)
mkdir -p "$TMP/worktrees"
git -C "$TMP/bare" worktree add -q --detach "$TMP/worktrees/6.18__rockchip64__arm64" "$BASE"
KTREE="$TMP/worktrees/6.18__rockchip64__arm64"
# Armbian's patcher commits on top of kernel_source_ref and may touch files.
(
  cd "$KTREE"
  printf 'patched working-tree text\n' > COPYING
  git commit -qam "Armbian patching summary README"
)
# An unrelated directory and a worktree without the commit must be ignored.
mkdir -p "$TMP/worktrees/not-a-repo"
git init -q "$TMP/worktrees/other"
git -C "$TMP/worktrees/other" commit -q --allow-empty -m other

# 1. Base commit is an ancestor of HEAD (patched), under simulated foreign ownership.
found=$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 mi50_find_kernel_source "$TMP/worktrees" "$BASE") \
  || fail "lookup failed for a patched, foreign-owned worktree"
[ "$found" = "$KTREE" ] || fail "wrong worktree: $found"

# 2. Without the scoped safe.directory, git refuses that same tree (guards the reason for it).
if GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git -C "$KTREE" rev-parse HEAD >/dev/null 2>&1; then
  fail "git did not simulate dubious ownership; test 1 proves nothing"
fi

# 3. Licenses come from the base commit, not the patched working tree.
GIT_TEST_ASSUME_DIFFERENT_OWNER=1 mi50_copy_kernel_licenses "$KTREE" "$BASE" "$TMP/out" \
  || fail "license copy failed"
grep -qx 'GPL-2.0 base text' "$TMP/out/COPYING" || fail "COPYING was not taken from the base commit"
[ -f "$TMP/out/LICENSES/preferred/GPL-2.0" ] || fail "LICENSES/ was not extracted"

# 4. A commit no worktree contains fails.
missing=$(printf '%040d' 0 | tr 0 a)
if mi50_find_kernel_source "$TMP/worktrees" "$missing" >/dev/null 2>&1; then
  fail "lookup succeeded for an absent commit"
fi

# 5. Two worktrees containing the commit fail as ambiguous.
git -C "$TMP/bare" worktree add -q --detach "$TMP/worktrees/second" "$BASE"
if mi50_find_kernel_source "$TMP/worktrees" "$BASE" >/dev/null 2>&1; then
  fail "lookup accepted two matching worktrees"
fi

echo "PASS: kernel source lookup handles patched, foreign-owned Armbian worktrees and copies base-commit licenses"
