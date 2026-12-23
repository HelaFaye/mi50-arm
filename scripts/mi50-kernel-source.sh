#!/usr/bin/env bash
# Locate and read the Armbian kernel source worktree for an image manifest.
# Sourced by create-mi50-resolute-notice-bundle.sh and its tests.

# Armbian creates cache/sources/linux-kernel-worktree/* inside its Docker build,
# so the tree is owned by root and a host user's git refuses it as "dubious
# ownership". Trust only the one candidate path, and only for read-only commands.
mi50_kernel_git() {
  local tree=$1
  shift
  git -c "safe.directory=$tree" -C "$tree" "$@"
}

# Print the single worktree under BASE whose history contains COMMIT.
# Armbian's patcher commits its patches on top of kernel_source_ref, so the
# manifest commit is an ancestor of the worktree HEAD, not HEAD itself.
mi50_find_kernel_source() {
  local base=$1 commit=$2 candidate found=""
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "invalid kernel commit: $commit" >&2; return 1; }
  [ -d "$base" ] || { echo "Armbian kernel source worktree root is missing: $base" >&2; return 1; }
  while IFS= read -r -d '' candidate; do
    [ -e "$candidate/.git" ] || continue
    mi50_kernel_git "$candidate" cat-file -e "$commit^{commit}" 2>/dev/null || continue
    mi50_kernel_git "$candidate" merge-base --is-ancestor "$commit" HEAD 2>/dev/null || continue
    if [ -n "$found" ]; then
      echo "multiple kernel source worktrees contain commit $commit" >&2
      return 1
    fi
    found=$candidate
  done < <(find "$base" -mindepth 1 -maxdepth 1 -type d -print0)
  [ -n "$found" ] || { echo "no Armbian kernel source worktree contains manifest commit $commit" >&2; return 1; }
  printf '%s\n' "$found"
}

# Copy COPYING and LICENSES/ exactly as they are at COMMIT, not from the
# patched working tree, into DEST.
mi50_copy_kernel_licenses() {
  local tree=$1 commit=$2 dest=$3
  mkdir -p "$dest"
  mi50_kernel_git "$tree" show "$commit:COPYING" > "$dest/COPYING" \
    || { echo "pinned Linux source has no COPYING at $commit" >&2; return 1; }
  [ -s "$dest/COPYING" ] || { echo "pinned Linux COPYING is empty at $commit" >&2; return 1; }
  mi50_kernel_git "$tree" cat-file -e "$commit:LICENSES" 2>/dev/null \
    || { echo "pinned Linux source has no LICENSES directory at $commit" >&2; return 1; }
  mi50_kernel_git "$tree" archive "$commit" LICENSES | tar -x -C "$dest" \
    || { echo "could not extract LICENSES from $commit" >&2; return 1; }
}
