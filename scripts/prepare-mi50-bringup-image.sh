#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[mi50-bringup-prepare] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[mi50-bringup-prepare] %s\n' "$*"; }

REPO_ROOT=$(printenv MI50_REPO 2>/dev/null || true)
if [ -z "$REPO_ROOT" ]; then
  REPO_ROOT=$(git -C "$(dirname -- "$0")" rev-parse --show-toplevel 2>/dev/null || true)
fi
[ -n "$REPO_ROOT" ] || fail 'Could not locate the mi50-arm checkout'
REPO_ROOT=$(git -C "$REPO_ROOT" rev-parse --show-toplevel)
REPO_SHA=$(git -C "$REPO_ROOT" rev-parse HEAD)
source "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env"
CLEAN=$(printenv MI50_CLEAN_BUILD 2>/dev/null || true)
ARMBIAN_REF=$(printenv MI50_ARMBIAN_REF 2>/dev/null || true)
[ -n "$ARMBIAN_REF" ] || ARMBIAN_REF=$MI50_ARMBIAN_FRAMEWORK_COMMIT
[ "$ARMBIAN_REF" = "$MI50_ARMBIAN_FRAMEWORK_COMMIT" ] || fail "Bring-up image Armbian pin is fixed at $MI50_ARMBIAN_FRAMEWORK_COMMIT; refusing $ARMBIAN_REF"
KERNEL_SOURCE_REF=commit:$MI50_KERNEL_SOURCE_COMMIT
UBOOT_SOURCE_REF=$MI50_UBOOT_REF
RKBIN_SOURCE_REF=$MI50_RKBIN_REF


[ -n "$CLEAN" ] || fail 'Set MI50_CLEAN_BUILD to the dedicated Armbian build checkout'
[[ "$ARMBIAN_REF" =~ ^[0-9a-f]{40}$ ]] || fail "MI50_ARMBIAN_REF must be a full immutable commit SHA: $ARMBIAN_REF"
for source_sha in "$MI50_KERNEL_SOURCE_COMMIT" "$MI50_UBOOT_COMMIT" "$MI50_RKBIN_COMMIT" "$MI50_ARMBIAN_FIRMWARE_COMMIT" "$MI50_LINUX_FIRMWARE_COMMIT"; do
  [[ "$source_sha" =~ ^[0-9a-f]{40}$ ]] || fail "Invalid immutable component source SHA: $source_sha"
done
[ -d "$CLEAN/.git" ] || [ -f "$CLEAN/.git" ] || fail "Armbian build checkout missing: $CLEAN"
[ "$(git -C "$CLEAN" rev-parse HEAD)" = "$ARMBIAN_REF" ] || fail "Armbian checkout does not match $ARMBIAN_REF"
[ -z "$(git -C "$CLEAN" status --porcelain --untracked-files=no)" ] || fail 'Tracked changes exist in the dedicated Armbian checkout'
[ -z "$(git -C "$REPO_ROOT" status --porcelain)" ] || fail 'mi50-arm source checkout must be clean and committed'

source "$REPO_ROOT/scripts/mi50-retired-kernel-patches.sh"

USERPATCHES="$CLEAN/userpatches"
OVERLAY="$USERPATCHES/overlay"
KERNEL_USERPATCH_DIR="$USERPATCHES/kernel/archive/rockchip64-6.18"
FAMILY_SOURCE="$REPO_ROOT/armbian/config/sources/families/rockchip-rk3588.conf"
FAMILY_TARGET="$USERPATCHES/config/sources/families/rockchip-rk3588.conf"
PROFILE="$USERPATCHES/config-mi50-bringup.conf"
CUSTOMIZE="$USERPATCHES/customize-image.sh"

for path in \
  "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env" \
  "$REPO_ROOT/armbian/patches/0002-armbian-rkbin-explicit-commit-ref.patch" \
  "$REPO_ROOT/armbian/extensions/mi50-amdgpu.sh" \
  "$REPO_ROOT/patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch" \
  "$REPO_ROOT/patches/0002-amdgpu-log-vega20-sriov-detection.patch" \
  "$FAMILY_SOURCE" \
  "$REPO_ROOT/armbian/image/overlay/mi50-bringup-customize-image-resolute.sh" \
  "$REPO_ROOT/scripts/mi50-bringup-collect.py" \
  "$REPO_ROOT/scripts/mi50-bringup-pci.py" \
  "$REPO_ROOT/scripts/mi50-bringup-dashboard.py" \
  "$REPO_ROOT/scripts/check-mi50.sh" \
  "$REPO_ROOT/armbian/image/overlay/mi50-bringup-collect.service" \
  "$REPO_ROOT/armbian/image/overlay/mi50-bringup.sh"; do
  [ -s "$path" ] || fail "Required MI50 bring-up source is missing: $path"
done

mkdir -p \
  "$USERPATCHES/config/sources/families" \
  "$USERPATCHES/extensions" \
  "$KERNEL_USERPATCH_DIR" \
  "$OVERLAY"

# This checkout is a dedicated generated build tree. Each staged file is
# replaced only when it is the regular file owned by this bring-up profile.
stage_file() {
  local source=$1 destination=$2 mode=$3 existing_sha256 legacy_sha256 recognized_legacy
  shift 3
  if [ -e "$destination" ] || [ -L "$destination" ]; then
    if [ ! -f "$destination" ] || [ -L "$destination" ]; then
      fail "Refusing non-regular staged path: $destination"
    fi
    if ! cmp -s "$source" "$destination"; then
      existing_sha256=$(sha256sum "$destination" | awk '{print $1}')
      recognized_legacy=0
      for legacy_sha256 in "$@"; do
        if [ "$existing_sha256" = "$legacy_sha256" ]; then
          recognized_legacy=1
          break
        fi
      done
      if [ "$recognized_legacy" -ne 1 ]; then
        fail "Existing staged file differs from the pinned source and is not a recognized prior MI50 revision: $destination"
      fi
      local temporary="${destination}.mi50-migration.${BASHPID}"
      if [ -e "$temporary" ] || [ -L "$temporary" ]; then
        fail "Refusing an existing staged migration temporary: $temporary"
      fi
      log "Migrating the exact prior MI50 staged file at $destination."
      install -m "$mode" "$source" "$temporary"
      if ! cmp -s "$source" "$temporary"; then
        rm -f -- "$temporary"
        fail "Migrated staged file differs from source: $destination"
      fi
      mv -- "$temporary" "$destination"
    fi
    chmod "$mode" "$destination"
    return 0
  fi
  install -m "$mode" "$source" "$destination"
  cmp -s "$source" "$destination" || fail "Staged file differs from source: $destination"
}

log "Staging MI50 kernel config, firmware integration, GTT coherency and Vega20 diagnostics patches."
# Migrate only the two exact prior MI50 extension revisions known to this
# builder: the pre-TTM-hook aa51dc60893fef128100cb10b551eaf6f885b78c version and
# the TTM-only 4b53d010d7cd42de27a578560355da3037dbd9c9 version.
# The latter predates the Vega20 virt/device object invalidation added later.
stage_file "$REPO_ROOT/armbian/extensions/mi50-amdgpu.sh" "$USERPATCHES/extensions/mi50-amdgpu.sh" 0644 1a2fb34d96b1053d380287806c8ea2b07d0f3e296d1af080457ae32d9a6407d0 d96b04dc450698d6821e74868cb069bd326ae2b6be678644781db61a8713ffe5
stage_file "$REPO_ROOT/patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch" \
  "$KERNEL_USERPATCH_DIR/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch" 0644
stage_file "$REPO_ROOT/patches/0002-amdgpu-log-vega20-sriov-detection.patch" \
  "$KERNEL_USERPATCH_DIR/0002-amdgpu-log-vega20-sriov-detection.patch" 0644
# Migrate only exact family overrides emitted by known MI50 builder revisions.
# The exact family config at builder commit
# 8081d83bccc947a0bece035b031ba8da0fc3ae9c is recorded by the retained
# four-thread kernel-stage attestation; arbitrary differences still fail closed.
stage_file "$FAMILY_SOURCE" "$FAMILY_TARGET" 0644 87bf3350cf39e028c05e86ff05dab463eaa52641e29121e0e2ce5f0dab74dd92 10dd912d007ddce7e21e471829f378276093df4c5cca23a86a4d1ff13dfda40d 8ace0a06c74627596fc8cfffc5826770ea2412e3eee7f7da75297f7989a1f4c7
grep -Fqx "    declare -g KERNELBRANCH=\"$KERNEL_SOURCE_REF\"" "$FAMILY_TARGET" \
  || fail "RK3588 family config does not pin $KERNEL_SOURCE_REF"
grep -Fqx "    declare -g BOOTBRANCH=\"$UBOOT_SOURCE_REF\"" "$FAMILY_TARGET" \
  || fail "RK3588 family config does not pin Radxa U-Boot $UBOOT_SOURCE_REF"
grep -Fqx "    declare -g BOOTSOURCE=\"$MI50_UBOOT_SOURCE_URL\"" "$FAMILY_TARGET" \
  || fail "RK3588 family config does not select pinned Radxa U-Boot source $MI50_UBOOT_SOURCE_URL"
grep -Fq 'function post_family_config__900_mi50_restore_pinned_radxa_uboot()' "$FAMILY_TARGET" \
  || fail 'RK3588 family config is missing the late MI50 U-Boot override hook'
grep -Fq 'declare -g BOOT_SCENARIO="spl-blobs"' "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not restore the spl-blobs boot scenario'
grep -Fq "MI50_RK3588_CORE_UBOOT_CUSTOM_POSTPROCESS=\"\$(declare -f uboot_custom_postprocess)\"" "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not snapshot the core U-Boot postprocessor'
grep -Fq "MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM=\"\$(declare -f write_uboot_platform)\"" "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not snapshot the core U-Boot platform writer'
grep -Fq "MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM_MTD=\"\$(declare -f write_uboot_platform_mtd)\"" "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not snapshot the core U-Boot MTD writer'
grep -Fq 'function mi50_restore_rk3588_core_uboot_hooks()' "$FAMILY_TARGET" \
  || fail 'RK3588 family config is missing its safe core-hook restore helper'
grep -Fq "eval \"\$MI50_RK3588_CORE_UBOOT_CUSTOM_POSTPROCESS\"" "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not restore the core U-Boot postprocessor'
grep -Fq "eval \"\$MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM\"" "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not restore the core U-Boot platform writer'
grep -Fq "eval \"\$MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM_MTD\"" "$FAMILY_TARGET" \
  || fail 'RK3588 family config does not restore the core U-Boot MTD writer'
grep -Fqx "    declare -g RKBIN_GIT_REF=\"$RKBIN_SOURCE_REF\"" "$FAMILY_TARGET" \
  || fail "RK3588 family config does not pin rkbin $RKBIN_SOURCE_REF"
grep -Fqx "    declare -g MAINLINE_FIRMWARE_BRANCH=\"$MI50_LINUX_FIRMWARE_REF\"" "$FAMILY_TARGET" \
  || fail "RK3588 family config does not pin linux-firmware $MI50_LINUX_FIRMWARE_REF"
if grep -Eq '^[[:space:]]*(declare[[:space:]].*|export[[:space:]]+)?ARMBIAN_FIRMWARE_BRANCH=' "$FAMILY_TARGET"; then
  fail "ARMBIAN_FIRMWARE_BRANCH is readonly before the userpatch family config is sourced; pass its pin through compile.sh CLI arguments"
fi
mi50_retire_kernel_userpatches "$CLEAN" "$KERNEL_USERPATCH_DIR"

log 'Writing a dedicated headless Armbian profile.'
PROFILE_TMP="$PROFILE.tmp.$$"
cat > "$PROFILE_TMP" <<'CONFIG'
# MI50 headless bring-up image: no desktop, no ROCm compiler/runtime payload.
BOARD="orangepi5-plus"
BRANCH="current"
RELEASE="resolute"

BUILD_MINIMAL="yes"
BUILD_DESKTOP="no"
BOOT_LOGO="no"
PLYMOUTH="no"
NETWORKING_STACK="systemd-networkd"

KERNEL_CONFIGURE="no"
KERNEL_GIT="shallow"
ENABLE_EXTENSIONS="mi50-amdgpu"
CONFIG
if [ -e "$PROFILE" ] || [ -L "$PROFILE" ]; then
  if [ ! -f "$PROFILE" ] || [ -L "$PROFILE" ]; then
    fail "Refusing non-regular image profile: $PROFILE"
  fi
  if ! cmp -s "$PROFILE_TMP" "$PROFILE"; then
    rm -f "$PROFILE_TMP"
    fail "Existing bring-up profile differs from the intended profile: $PROFILE"
  fi
  rm -f "$PROFILE_TMP"
else
  mv "$PROFILE_TMP" "$PROFILE"
fi

log 'Staging read-only diagnostics and headless customizer.'
stage_file "$REPO_ROOT/scripts/mi50-bringup-collect.py" "$OVERLAY/mi50-bringup-collect.py" 0755
stage_file "$REPO_ROOT/scripts/mi50-bringup-pci.py" "$OVERLAY/mi50-bringup-pci.py" 0755
stage_file "$REPO_ROOT/scripts/mi50-bringup-dashboard.py" "$OVERLAY/mi50-bringup-dashboard.py" 0755
stage_file "$REPO_ROOT/scripts/check-mi50.sh" "$OVERLAY/check-mi50.sh" 0755
stage_file "$REPO_ROOT/armbian/image/overlay/mi50-bringup-collect.service" "$OVERLAY/mi50-bringup-collect.service" 0644
stage_file "$REPO_ROOT/armbian/image/overlay/mi50-bringup.sh" "$OVERLAY/mi50-bringup.sh" 0644
stage_file "$REPO_ROOT/armbian/image/overlay/mi50-bringup-customize-image-resolute.sh" \
  "$OVERLAY/mi50-customize-image.sh" 0755

CUSTOMIZE_BLOCK=$(cat <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
# BEGIN mi50-arm headless bring-up image integration
if [ ! -x /tmp/overlay/mi50-customize-image.sh ]; then
  echo "mi50-arm: /tmp/overlay/mi50-customize-image.sh missing" >&2
  exit 1
fi
/tmp/overlay/mi50-customize-image.sh "$@"
# END mi50-arm headless bring-up image integration
HOOK
)
CUSTOMIZE_TMP="$CUSTOMIZE.tmp.$$"
printf '%s\n' "$CUSTOMIZE_BLOCK" > "$CUSTOMIZE_TMP"
if [ -e "$CUSTOMIZE" ] || [ -L "$CUSTOMIZE" ]; then
  if [ ! -f "$CUSTOMIZE" ] || [ -L "$CUSTOMIZE" ]; then
    fail "Refusing non-regular image customizer: $CUSTOMIZE"
  fi
  if ! cmp -s "$CUSTOMIZE_TMP" "$CUSTOMIZE"; then
    rm -f "$CUSTOMIZE_TMP"
    fail "Existing Armbian customizer differs from the headless integration: $CUSTOMIZE"
  fi
  rm -f "$CUSTOMIZE_TMP"
else
  mv "$CUSTOMIZE_TMP" "$CUSTOMIZE"
fi
chmod 0755 "$CUSTOMIZE"

log 'Writing immutable source and staged-file provenance into the image.'
MI50_REPO_SHA="$REPO_SHA" ARMBIAN_REF="$ARMBIAN_REF" KERNEL_SOURCE_REF="$KERNEL_SOURCE_REF" \
  MI50_UBOOT_SOURCE_URL="$MI50_UBOOT_SOURCE_URL" MI50_UBOOT_REF="$MI50_UBOOT_REF" MI50_UBOOT_COMMIT="$MI50_UBOOT_COMMIT" \
  MI50_RKBIN_SOURCE_URL="$MI50_RKBIN_SOURCE_URL" MI50_RKBIN_REF="$MI50_RKBIN_REF" MI50_RKBIN_COMMIT="$MI50_RKBIN_COMMIT" \
  MI50_RK3588_BOOT_SCENARIO="$MI50_RK3588_BOOT_SCENARIO" MI50_RK3588_DDR_BLOB="$MI50_RK3588_DDR_BLOB" MI50_RK3588_BL31_BLOB="$MI50_RK3588_BL31_BLOB" \
  MI50_ARMBIAN_FIRMWARE_SOURCE_URL="$MI50_ARMBIAN_FIRMWARE_SOURCE_URL" MI50_ARMBIAN_FIRMWARE_REF="$MI50_ARMBIAN_FIRMWARE_REF" MI50_ARMBIAN_FIRMWARE_COMMIT="$MI50_ARMBIAN_FIRMWARE_COMMIT" \
  MI50_LINUX_FIRMWARE_SOURCE_URL="$MI50_LINUX_FIRMWARE_SOURCE_URL" MI50_LINUX_FIRMWARE_REF="$MI50_LINUX_FIRMWARE_REF" MI50_LINUX_FIRMWARE_COMMIT="$MI50_LINUX_FIRMWARE_COMMIT" \
  python3 - "$OVERLAY/mi50-bringup-image.json" "$REPO_ROOT" "$OVERLAY" "$KERNEL_USERPATCH_DIR" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import sys

destination = Path(sys.argv[1])
repo = Path(sys.argv[2])
overlay = Path(sys.argv[3])
kernel_userpatch_dir = Path(sys.argv[4])

def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

inputs = [
    "armbian/config/mi50-bringup-source-pins.env",
    "armbian/patches/0002-armbian-rkbin-explicit-commit-ref.patch",
    "armbian/extensions/mi50-amdgpu.sh",
    "patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch",
    "patches/0002-amdgpu-log-vega20-sriov-detection.patch",
    "armbian/config/sources/families/rockchip-rk3588.conf",
    "scripts/check-mi50.sh",
    "scripts/mi50-bringup-collect.py",
    "scripts/mi50-bringup-pci.py",
    "scripts/mi50-bringup-dashboard.py",
    "armbian/image/overlay/mi50-bringup-customize-image-resolute.sh",
    "armbian/image/overlay/mi50-bringup-collect.service",
]
manifest = {
    "schema": "mi50-bringup-image-v1",
    "profile": "headless",
    "board": "orangepi5-plus",
    "distribution": "Ubuntu 26.04 Resolute",
    "kernel_series": "6.18.70",
    "kernel_source_ref": os.environ["KERNEL_SOURCE_REF"],
    "armbian_repository": "https://github.com/armbian/build.git",
    "armbian_commit": os.environ["ARMBIAN_REF"],
    "boot_chain": {
        "u_boot_repository": os.environ["MI50_UBOOT_SOURCE_URL"],
        "u_boot_ref": os.environ["MI50_UBOOT_REF"],
        "u_boot_commit": os.environ["MI50_UBOOT_COMMIT"],
        "rkbin_repository": os.environ["MI50_RKBIN_SOURCE_URL"],
        "rkbin_ref": os.environ["MI50_RKBIN_REF"],
        "rkbin_commit": os.environ["MI50_RKBIN_COMMIT"],
        "boot_scenario": os.environ["MI50_RK3588_BOOT_SCENARIO"],
        "ddr_blob": os.environ["MI50_RK3588_DDR_BLOB"],
        "bl31_blob": os.environ["MI50_RK3588_BL31_BLOB"],
        "atf_compiled": False,
    },
    "firmware": {
        "armbian_firmware_repository": os.environ["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"],
        "armbian_firmware_ref": os.environ["MI50_ARMBIAN_FIRMWARE_REF"],
        "armbian_firmware_commit": os.environ["MI50_ARMBIAN_FIRMWARE_COMMIT"],
        "linux_firmware_repository": os.environ["MI50_LINUX_FIRMWARE_SOURCE_URL"],
        "linux_firmware_ref": os.environ["MI50_LINUX_FIRMWARE_REF"],
        "linux_firmware_commit": os.environ["MI50_LINUX_FIRMWARE_COMMIT"],
    },
    "mi50_arm_repository": "https://github.com/HelaFaye/mi50-arm.git",
    "mi50_arm_commit": os.environ["MI50_REPO_SHA"],
    "build_desktop": False,
    "build_minimal": True,
    "rocm_payload_included": False,
    "source_sha256": {name: sha256(repo / name) for name in inputs},
    "staged_kernel_patches_sha256": {
        "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch": sha256(kernel_userpatch_dir / "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"),
        "0002-amdgpu-log-vega20-sriov-detection.patch": sha256(kernel_userpatch_dir / "0002-amdgpu-log-vega20-sriov-detection.patch"),
    },
    "staged_sha256": {
        name: sha256(overlay / name) for name in (
            "mi50-bringup-collect.py",
            "mi50-bringup-pci.py",
            "mi50-bringup-dashboard.py",
            "check-mi50.sh",
            "mi50-customize-image.sh",
            "mi50-bringup-collect.service",
            "mi50-bringup.sh",
        )
    },
}
destination.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY
chmod 0644 "$OVERLAY/mi50-bringup-image.json"
bash -n "$CUSTOMIZE"
bash -n "$OVERLAY/mi50-customize-image.sh"
python3 -m py_compile "$OVERLAY/mi50-bringup-collect.py" "$OVERLAY/mi50-bringup-pci.py" "$OVERLAY/mi50-bringup-dashboard.py"

grep -Fqx 'BUILD_MINIMAL="yes"' "$PROFILE"
grep -Fqx 'BUILD_DESKTOP="no"' "$PROFILE"
grep -Fqx 'ENABLE_EXTENSIONS="mi50-amdgpu"' "$PROFILE"
grep -Fq 'mi50-arm headless bring-up image integration' "$CUSTOMIZE"
test -s "$OVERLAY/mi50-bringup-image.json"
test -s "$KERNEL_USERPATCH_DIR/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"
test -s "$KERNEL_USERPATCH_DIR/0002-amdgpu-log-vega20-sriov-detection.patch"
cmp -s "$REPO_ROOT/patches/0002-amdgpu-log-vega20-sriov-detection.patch" "$KERNEL_USERPATCH_DIR/0002-amdgpu-log-vega20-sriov-detection.patch"
git -C "$CLEAN" apply --check "$REPO_ROOT/armbian/patches/0002-armbian-rkbin-explicit-commit-ref.patch"

log 'Headless MI50 Armbian profile and diagnostic overlay are staged.'
printf 'Armbian checkout: %s\n' "$CLEAN"
printf 'MI50 source commit: %s\n' "$REPO_SHA"
printf 'Armbian commit: %s\n' "$ARMBIAN_REF"
printf 'Kernel source: %s\n' "$KERNEL_SOURCE_REF"
printf 'Image profile: %s\n' "$PROFILE"
