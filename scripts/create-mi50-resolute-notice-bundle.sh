#!/usr/bin/env bash
# Build an artifact-bound SPDX SBOM and license/notice bundle from a finished image.
# Usage: scripts/create-mi50-resolute-notice-bundle.sh IMAGE REPORT_DIR SOURCE_ROOT ROCM_WORK_ROOT ARMBIAN_ROOT
set -Eeuo pipefail

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"; }

[ "$#" -eq 5 ] || fail "usage: $0 IMAGE REPORT_DIR SOURCE_ROOT ROCM_WORK_ROOT ARMBIAN_ROOT"
IMAGE=$(realpath -e -- "$1")
REPORT_DIR=$(realpath -e -- "$2")
SOURCE_ROOT=$(realpath -e -- "$3")
ROCM_WORK_ROOT=$(realpath -e -- "$4")
ARMBIAN_ROOT=$(realpath -e -- "$5")
[ -f "$IMAGE" ] || fail "image is not a regular file: $IMAGE"
[ -d "$REPORT_DIR" ] || fail "report directory does not exist: $REPORT_DIR"
for command in realpath sha256sum python3 git find tar mount umount losetup readlink; do need "$command"; done
sudo -n true 2>/dev/null || fail "sudo authorization is required; run sudo -v first"

MANIFEST=$(find "$REPORT_DIR" -maxdepth 1 -type f -name '*.manifest.json' -print -quit)
if [ -z "$MANIFEST" ] || [ ! -s "$MANIFEST" ]; then
  fail "image manifest is missing from $REPORT_DIR"
fi
IMAGE_SHA=$(sha256sum "$IMAGE" | awk '{print $1}')
MANIFEST_IMAGE_SHA=$(python3 - "$MANIFEST" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8")).get("image_sha256", ""))
PY
)
[ "$IMAGE_SHA" = "$MANIFEST_IMAGE_SHA" ] || fail "raw image SHA-256 does not match its manifest"

SOURCE_COMMIT=$(python3 - "$MANIFEST" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8")).get("mi50_arm_commit", ""))
PY
)
ARMBIAN_COMMIT=$(python3 - "$MANIFEST" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8")).get("armbian_build_commit", ""))
PY
)
[[ "$SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "manifest has no immutable mi50-arm source commit"
[[ "$ARMBIAN_COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "manifest has no immutable Armbian build commit"
git -C "$SOURCE_ROOT" cat-file -e "$SOURCE_COMMIT^{commit}"   || fail "mi50-arm source commit is unavailable in $SOURCE_ROOT: $SOURCE_COMMIT"
git -C "$ARMBIAN_ROOT" cat-file -e "$ARMBIAN_COMMIT^{commit}"   || fail "Armbian source commit is unavailable in $ARMBIAN_ROOT: $ARMBIAN_COMMIT"
[ "$(git -C "$ARMBIAN_ROOT" rev-parse HEAD)" = "$ARMBIAN_COMMIT" ]   || fail "Armbian checkout HEAD does not match the image manifest"

WORK=$(mktemp -d "$REPORT_DIR/.mi50-notices.XXXXXX")
MNT=$(mktemp -d)
LOOP=""
MOUNTED=0
cleanup() {
  if [ "$MOUNTED" -eq 1 ]; then sudo -n umount -- "$MNT" >/dev/null 2>&1 || true; fi
  if [ -n "$LOOP" ]; then sudo -n losetup -d "$LOOP" >/dev/null 2>&1 || true; fi
  rm -rf -- "$MNT" "$WORK"
}
trap cleanup EXIT

LOOP=$(sudo -n losetup --find --show --read-only --partscan "$IMAGE")   || fail "could not attach the raw image read-only"
PART="${LOOP}p1"
sudo -n udevadm settle >/dev/null 2>&1 || true
tries=0
while [ ! -b "$PART" ] && [ "$tries" -lt 50 ]; do
  tries=$((tries + 1))
  sleep 0.1
done
[ -b "$PART" ] || fail "root partition device did not appear: $PART"
sudo -n mount -o ro,noload "$PART" "$MNT" || fail "could not mount image root partition read-only"
MOUNTED=1
[ -r "$MNT/var/lib/dpkg/status" ] || fail "mounted image has no dpkg package database"
[ -d "$MNT/opt/rocm" ] || fail "mounted image has no /opt/rocm prefix"
grep -q '^VERSION_CODENAME=resolute$' "$MNT/etc/os-release"   || fail "mounted image is not Ubuntu Resolute"

NOTICE_ROOT="$WORK/notices"
mkdir -p "$NOTICE_ROOT/project" "$NOTICE_ROOT/rocm-source-licenses" \
  "$NOTICE_ROOT/armbian-source-licenses" "$NOTICE_ROOT/installed-prefix" \
  "$NOTICE_ROOT/os-package-and-firmware"

# Preserve project attribution and the exact source-closure inventory at the
# commit that produced this image, not the potentially newer working-tree docs.
for path in CREDITS.md THIRD_PARTY_INVENTORY.md docs/PATCH-PROVENANCE.md; do
  mkdir -p "$NOTICE_ROOT/project/$(dirname "$path")"
  git -C "$SOURCE_ROOT" show "$SOURCE_COMMIT:$path" > "$NOTICE_ROOT/project/$path"     || fail "cannot retrieve $path from image source commit $SOURCE_COMMIT"
done

# Check every source checkout against the immutable commits in the image
# manifest, then retain all license/copyright/notice files (including nested
# LLVM/Comgr third-party notices).
declare -a SOURCE_MAP=(
  "ROCM_CMAKE_COMMIT:rocm-cmake"
  "LLVM_PROJECT_COMMIT:llvm-project"
  "ROCR_RUNTIME_COMMIT:ROCR-Runtime"
  "ROCMINFO_COMMIT:rocminfo"
  "HIP_COMMIT:HIP"
  "CLR_COMMIT:clr"
  "ROCBLAS_COMMIT:rocBLAS"
  "TENSILE_COMMIT:Tensile"
  "HIPBLAS_COMMON_COMMIT:hipBLAS-common"
  "HIPBLAS_COMMIT:hipBLAS"
  "MSGPACK_COMMIT:msgpack-c"
)
for entry in "${SOURCE_MAP[@]}"; do
  key=${entry%%:*}
  name=${entry#*:}
  source_dir="$ROCM_WORK_ROOT/sources/$name"
  [ -d "$source_dir/.git" ] || fail "pinned source checkout is missing: $source_dir"
  expected=$(python3 - "$MANIFEST" "$key" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8")).get("rocm_source_commits", {}).get(sys.argv[2], ""))
PY
)
  actual=$(git -C "$source_dir" rev-parse HEAD)
  [[ "$expected" =~ ^[0-9a-f]{40}$ ]] || fail "manifest source pin missing or invalid: $key"
  [ "$actual" = "$expected" ] || fail "$name checkout is at $actual, expected $expected"
  count=0
  while IFS= read -r -d '' file; do
    relative=${file#"$source_dir"/}
    destination="$NOTICE_ROOT/rocm-source-licenses/$name/$relative"
    mkdir -p "$(dirname "$destination")"
    cp -p -- "$file" "$destination"
    count=$((count+1))
  done < <(
    find "$source_dir" -path "$source_dir/.git" -prune -o -type f \
      \( -iname 'license' -o -iname 'license.*' -o -iname 'licence' \
         -o -iname 'licence.*' -o -iname 'copying*' -o -iname 'notice*' \
         -o -iname 'copyright' \) -print0
  )
  [ "$count" -gt 0 ] || fail "no license/notice files found in pinned source: $name"
  printf '[mi50-notices] %s: %s license/notice files at %s\n' "$name" "$count" "$actual"
done

# Retain the exact Linux kernel source licensing materials corresponding
# to kernel_source_ref. Armbian's pinned framework defines the default tree as
# cache/sources/linux-kernel-worktree/<major>__<family>__<arch>; match by commit
# rather than assuming a directory name or trusting a version label.
KERNEL_COMMIT=$(python3 - "$MANIFEST" <<'PY'
import json, re, sys
value = json.load(open(sys.argv[1], encoding="utf-8")).get("kernel_source_ref", "")
match = re.fullmatch(r"commit:([0-9a-f]{40})", value)
if not match:
    raise SystemExit("manifest kernel_source_ref is not an immutable commit")
print(match.group(1))
PY
)
KERNEL_SOURCE_BASE="$ARMBIAN_ROOT/cache/sources/linux-kernel-worktree"
[ -d "$KERNEL_SOURCE_BASE" ] || fail "Armbian kernel source worktree root is missing: $KERNEL_SOURCE_BASE"
KERNEL_SOURCE_DIR=""
while IFS= read -r -d '' candidate; do
  [ -f "$candidate/.git" ] || [ -d "$candidate/.git" ] || continue
  actual=$(git -C "$candidate" rev-parse HEAD 2>/dev/null || true)
  if [ "$actual" = "$KERNEL_COMMIT" ]; then
    if [ -n "$KERNEL_SOURCE_DIR" ]; then
      fail "multiple kernel source worktrees match commit $KERNEL_COMMIT"
    fi
    KERNEL_SOURCE_DIR=$candidate
  fi
done < <(find "$KERNEL_SOURCE_BASE" -mindepth 1 -maxdepth 1 -type d -print0)
[ -n "$KERNEL_SOURCE_DIR" ] || fail "no Armbian kernel source worktree matches manifest commit $KERNEL_COMMIT"
mkdir -p "$NOTICE_ROOT/kernel-source-licenses"
[ -s "$KERNEL_SOURCE_DIR/COPYING" ] || fail "pinned Linux source tree has no COPYING file"
cp -p "$KERNEL_SOURCE_DIR/COPYING" "$NOTICE_ROOT/kernel-source-licenses/COPYING"
[ -d "$KERNEL_SOURCE_DIR/LICENSES" ] || fail "pinned Linux source tree has no LICENSES directory"
cp -a "$KERNEL_SOURCE_DIR/LICENSES" "$NOTICE_ROOT/kernel-source-licenses/LICENSES"
printf '%s\n' "Linux kernel source commit: $KERNEL_COMMIT" \
  > "$NOTICE_ROOT/kernel-source-licenses/SOURCE-COMMIT.txt"

# Retain Armbian framework license/copyright texts at the exact image pin.
armbian_count=0
while IFS= read -r -d '' file; do
  relative=${file#"$ARMBIAN_ROOT"/}
  destination="$NOTICE_ROOT/armbian-source-licenses/$relative"
  mkdir -p "$(dirname "$destination")"
  cp -p -- "$file" "$destination"
  armbian_count=$((armbian_count+1))
done < <(
  find "$ARMBIAN_ROOT" -path "$ARMBIAN_ROOT/.git" -prune -o \
    -path "$ARMBIAN_ROOT/.tmp" -prune -o \
    -path "$ARMBIAN_ROOT/cache" -prune -o \
    -path "$ARMBIAN_ROOT/output" -prune -o -type f \
    \( -iname 'license' -o -iname 'license.*' -o -iname 'licence' \
       -o -iname 'licence.*' -o -iname 'copying*' -o -iname 'notice*' \
       -o -iname 'copyright' \) -print0
)
[ "$armbian_count" -gt 0 ] || fail "no Armbian source license/notice files found"

# Preserve the actual installed ROCm documentation and license files.
ROCM_LIST="$WORK/rocm-installed.list0"
(
  cd "$MNT"
  find opt/rocm/share/doc -type f -print0 2>/dev/null
  find opt/rocm -type f \( -iname 'license' -o -iname 'license.*' \
    -o -iname 'licence' -o -iname 'licence.*' -o -iname 'copying*' \
    -o -iname 'notice*' \) -print0
) > "$ROCM_LIST"
sort -zu "$ROCM_LIST" -o "$ROCM_LIST"
[ -s "$ROCM_LIST" ] || fail "installed /opt/rocm license and documentation files are missing"
tar -C "$MNT" --null --files-from="$ROCM_LIST" \
  -czf "$NOTICE_ROOT/installed-prefix/rocm-installed-docs-and-licenses.tar.gz"

# Preserve all package copyright notices, common license texts, firmware
# license files, the target dpkg status database and the firmware file hashes.
OS_LIST="$WORK/os-notices.list0"
(
  cd "$MNT"
  find usr/share/doc -type f -name copyright -print0 2>/dev/null
  for firmware_root in lib/firmware usr/lib/firmware; do
    if [ -d "$firmware_root" ]; then
      find "$firmware_root" -type f \
        \( -iname 'license*' -o -iname 'licence*' -o -iname 'copyright*' -o -iname 'notice*' \) \
        -print0
    fi
  done
  [ ! -d usr/share/common-licenses ] || printf '%s\0' usr/share/common-licenses
  printf '%s\0' var/lib/dpkg/status etc/os-release
) > "$OS_LIST"
[ -s "$OS_LIST" ] || fail "installed package/firmware notice inventory is empty"
tar -C "$MNT" --null --files-from="$OS_LIST" \
  -czf "$NOTICE_ROOT/os-package-and-firmware/installed-package-copyright-and-firmware-notices.tar.gz"
FW_AMDGPU_ROOT=$(realpath -e "$MNT/lib/firmware/amdgpu" 2>/dev/null || true)
if [ -z "$FW_AMDGPU_ROOT" ]; then
  FW_AMDGPU_ROOT=$(realpath -e "$MNT/usr/lib/firmware/amdgpu" 2>/dev/null || true)
fi
[ -n "$FW_AMDGPU_ROOT" ] || fail "no AMDGPU firmware directory was found"
case "$FW_AMDGPU_ROOT" in
  "$MNT"/*) ;;
  *) fail "resolved AMDGPU firmware path escaped the mounted image: $FW_AMDGPU_ROOT" ;;
esac
FW_AMDGPU_REL=${FW_AMDGPU_ROOT#"$MNT"/}
(
  cd "$MNT"
  find "$FW_AMDGPU_REL" -type f -print0 | sort -z | xargs -0 -r sha256sum
) > "$NOTICE_ROOT/os-package-and-firmware/amdgpu-firmware.sha256"
[ -s "$NOTICE_ROOT/os-package-and-firmware/amdgpu-firmware.sha256" ] \
  || fail "no AMDGPU firmware files were found to inventory"

# Generate an SPDX package/source inventory directly from the mounted image.
python3 "$SOURCE_ROOT/scripts/create-mi50-resolute-sbom.py" \
  "$MNT" "$MANIFEST" "$IMAGE_SHA" "$WORK/mi50-image-sbom.spdx.json"

NOTICE_NAME="mi50-resolute-notices-${IMAGE_SHA:0:12}.tar.gz"
NOTICE_ARCHIVE="$WORK/$NOTICE_NAME"
tar -C "$WORK" -czf "$NOTICE_ARCHIVE" notices

COMPRESSED_SHA=$(python3 - "$MANIFEST" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8")).get("compressed_image_sha256", ""))
PY
)
SBOM_SHA=$(sha256sum "$WORK/mi50-image-sbom.spdx.json" | awk '{print $1}')
NOTICE_SHA=$(sha256sum "$NOTICE_ARCHIVE" | awk '{print $1}')
cat > "$WORK/README-notices.txt" <<EOF
MI50 Resolute Orange Pi 5 Plus — artifact SBOM and notice bundle
================================================================

Raw image SHA-256: $IMAGE_SHA
Compressed image SHA-256: $COMPRESSED_SHA
Image source commit: $SOURCE_COMMIT
Armbian build commit: $ARMBIAN_COMMIT
SPDX 2.3 SBOM: mi50-image-sbom.spdx.json
SPDX SBOM SHA-256: $SBOM_SHA
Notice archive: $NOTICE_NAME
Notice archive SHA-256: $NOTICE_SHA

The SBOM inventories installed Debian/Ubuntu packages from the target
image's dpkg database and the immutable ROCm, Armbian, Linux and mi50-arm
source commits recorded in the image manifest.

SPDX license and copyright fields are NOASSERTION where package metadata
does not provide a reliable per-package SPDX expression. The notice archive
preserves pinned-source license/notice files, installed /opt/rocm documentation,
OS package copyright files, common-license texts, firmware license files,
firmware hashes, and the source attribution/inventory documents.

This inventory is artifact-derived but is not a legal opinion, a statement
that every third-party term permits redistribution, or a substitute for
reviewing proprietary/restricted firmware terms. The repository's CREDITS.md
and THIRD_PARTY_INVENTORY.md remain part of this bundle.
EOF

for path in "$WORK/mi50-image-sbom.spdx.json" "$NOTICE_ARCHIVE" "$WORK/README-notices.txt"; do
  [ ! -e "$REPORT_DIR/$(basename "$path")" ] || fail "refusing to overwrite existing report asset: $(basename "$path")"
done
mv -- "$WORK/mi50-image-sbom.spdx.json" "$REPORT_DIR/"
mv -- "$NOTICE_ARCHIVE" "$REPORT_DIR/"
mv -- "$WORK/README-notices.txt" "$REPORT_DIR/"
(
  cd "$REPORT_DIR"
  sha256sum mi50-image-sbom.spdx.json > mi50-image-sbom.spdx.json.sha256
  sha256sum "$NOTICE_NAME" > "$NOTICE_NAME.sha256"
)
DOWNLOAD_README="$WORK/README-download.txt"
cp -- "$REPORT_DIR/README-download.txt" "$DOWNLOAD_README"
cat >> "$DOWNLOAD_README" <<EOF

SOFTWARE BILL OF MATERIALS AND NOTICES
--------------------------------------
The release also includes mi50-image-sbom.spdx.json and $NOTICE_NAME.
See README-notices.txt for the artifact-bound package/source inventory,
included license and copyright materials, and the scope of license assertions.
EOF
mv -- "$DOWNLOAD_README" "$REPORT_DIR/README-download.txt"

printf '[mi50-notices] SPDX SBOM: %s/mi50-image-sbom.spdx.json\n' "$REPORT_DIR"
printf '[mi50-notices] Notice bundle: %s/%s\n' "$REPORT_DIR" "$NOTICE_NAME"
printf '[mi50-notices] SBOM SHA256: %s\n' "$SBOM_SHA"
printf '[mi50-notices] Notice SHA256: %s\n' "$NOTICE_SHA"
