#!/usr/bin/env bash
# fetch-arm-pcie-gpu-patches.sh - copy Mario Bălănică's arm-pcie-gpu-patches
# (GPL-2.0, https://github.com/mariobalanica/arm-pcie-gpu-patches) into a kernel
# patch directory, pinned to a reviewed commit.
#
#   ./scripts/fetch-arm-pcie-gpu-patches.sh <kernel-major.minor> <dest-dir>
#
# Example for Armbian (edge = 7.3, current = 6.18):
#   ./scripts/fetch-arm-pcie-gpu-patches.sh 7.3 ~/build/userpatches/kernel/archive/rockchip64-7.3
#
# The series is picked like its README says: the newest linux/<version> that is
# <= your kernel. Files keep their upstream names and authorship headers, and
# are prefixed 0900- so they sort after this repo's own patches.
set -euo pipefail

REPO=${ARM_PCIE_GPU_PATCHES_REPO:-https://github.com/mariobalanica/arm-pcie-gpu-patches}
# Reviewed in the December 2026 audit: its linux/6.16 series applies to v6.17, v6.18 and v7.3.
COMMIT=${ARM_PCIE_GPU_PATCHES_COMMIT:-1c7098dc076d14f23548df72bfd8cf85511a716b}

if [ "$#" -ne 2 ] || [[ ! "$1" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "usage: $0 <kernel-major.minor> <dest-dir>" >&2
  exit 2
fi
KVER=$1
DEST=$2

ver_le() { # ver_le A B: A <= B for MAJOR.MINOR
  local a_major=${1%%.*} a_minor=${1#*.} b_major=${2%%.*} b_minor=${2#*.}
  (( a_major < b_major || (a_major == b_major && a_minor <= b_minor) ))
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
git -C "$WORK" init -q
git -C "$WORK" remote add origin "$REPO"
git -C "$WORK" fetch -q --depth 1 origin "$COMMIT"
git -C "$WORK" checkout -q --detach FETCH_HEAD
[ "$(git -C "$WORK" rev-parse HEAD)" = "$COMMIT" ] || { echo "fetched commit mismatch" >&2; exit 1; }

SERIES=""
for dir in "$WORK"/linux/*/; do
  v=$(basename "$dir")
  [[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] || continue
  if ver_le "$v" "$KVER" && { [ -z "$SERIES" ] || ver_le "$SERIES" "$v"; }; then
    SERIES=$v
  fi
done
[ -n "$SERIES" ] || { echo "no arm-pcie-gpu-patches series for kernel $KVER" >&2; exit 1; }

mkdir -p "$DEST"
n=0
for p in "$WORK/linux/$SERIES"/*.patch; do
  install -m 0644 "$p" "$DEST/0900-$(basename "$p")"
  n=$((n + 1))
done
echo "Copied $n patches (series linux/$SERIES @ ${COMMIT:0:7}) to $DEST"
echo "They are GPL-2.0 by Mario Bălănică; keep their From:/Signed-off-by: headers."
