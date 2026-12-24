#!/usr/bin/env bash
set -Eeuo pipefail

# Prepare the MI50 ROCm/HIP plus rocBLAS/hipBLAS overlay for a clean Armbian Resolute
# Orange Pi 5 Plus image. Run from the mi50-arm repository root:
#   bash /path/to/prepare-mi50-resolute-image.sh

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log()  { printf '\n[mi50-image] %s\n' "$*"; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
MI50_REPO="${MI50_REPO:-$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || true)}"
if [ -z "$MI50_REPO" ] || ! git -C "$MI50_REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    fail 'Could not identify a valid mi50-arm Git checkout; set MI50_REPO to its worktree path.'
fi
MI50_REPO="$(git -C "$MI50_REPO" rev-parse --show-toplevel)"
MI50_REPO="$(cd "$MI50_REPO" && pwd -P)"
source "$MI50_REPO/scripts/mi50-downstream-layer.sh"
mi50_validate_downstream_layer || fail 'Downstream image-layer validation failed.'

# The builder storage root. ci-build-mi50-resolute-image.sh passes its
# builder root; a direct run must name the volume explicitly.
[ -n "${MI50_VOLUME:-}" ] || fail 'Set MI50_VOLUME to the builder storage directory (ci-build-mi50-resolute-image.sh sets it from MI50_BUILDER_ROOT).'
VOLUME="$MI50_VOLUME"
AREA="${MI50_AREA:-$VOLUME/ArmbianOPi5P}"
ARMBIAN_BUILD="${MI50_ARMBIAN_BUILD:-$AREA/build}"
CLEAN="${MI50_CLEAN_BUILD:-$AREA/build-mi50-clean}"
ROOT="${MI50_ROCM_WORK_ROOT:-$ARMBIAN_BUILD/cache/mi50-arm64-cross}"
PREFIX="$ROOT/target-rocm"
STAGE="${MI50_IMAGE_STAGE:-$AREA/mi50-resolute-stage}"
STAGED_ROCM="$STAGE/opt/rocm"
USERPATCHES="$CLEAN/userpatches"
OVERLAY="$USERPATCHES/overlay"
PAYLOAD="$OVERLAY/mi50-rocm-arm64.tar.gz"
FAMILY_CONFIG_SOURCE="$MI50_REPO/armbian/config/sources/families/rockchip-rk3588.conf"

[ -d "$VOLUME" ] || fail "External volume is not mounted: $VOLUME"
[ -d "$ARMBIAN_BUILD/.git" ] || fail "Original Armbian checkout missing: $ARMBIAN_BUILD"
[ -d "$CLEAN/.git" ] || fail "Isolated Armbian checkout missing: $CLEAN"
[ -x "$PREFIX/bin/hipcc" ] || fail "Missing cross-built hipcc: $PREFIX/bin/hipcc"
[ -x "$PREFIX/bin/rocminfo" ] || fail "Missing cross-built rocminfo: $PREFIX/bin/rocminfo"
[ -x "$PREFIX/llvm/bin/clang" ] || fail "Missing target LLVM clang: $PREFIX/llvm/bin/clang"
[ -x "$PREFIX/llvm/bin/clang++" ] || fail "Missing target LLVM clang++: $PREFIX/llvm/bin/clang++"
[ -f "$MI50_REPO/armbian/extensions/mi50-amdgpu.sh" ] || fail 'MI50 Armbian extension missing from repo.'
[ -f "$MI50_REPO/patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch" ] || fail 'GTT coherency patch missing from repo.'
[ -f "$MI50_REPO/armbian/image/overlay/mi50-customize-image-resolute.sh" ] || fail 'Resolute MI50 image customizer missing from repo.'
[ -s "$FAMILY_CONFIG_SOURCE" ] || fail "Pinned Armbian family override missing from repo: $FAMILY_CONFIG_SOURCE"

log 'Checking that the original Armbian checkout remains untouched by this setup.'
git -C "$ARMBIAN_BUILD" status --short --branch

log 'Preparing an isolated /opt/rocm staging prefix.'
if [ -e "$STAGE" ]; then
    [ -d "$STAGED_ROCM" ] || fail "Staging path exists without opt/rocm: $STAGE; inspect it manually."
    log "Reusing existing staging prefix: $STAGED_ROCM"
else
    mkdir -p "$STAGE/opt"
    cp -a "$PREFIX" "$STAGED_ROCM"
fi

# These two symlinks were created by the cross-build with absolute host paths.
# Rewrite them only in the staging copy, never in target-rocm itself.
ln -sfn ../llvm/bin/clang "$STAGED_ROCM/bin/amdclang"
ln -sfn ../llvm/bin/clang++ "$STAGED_ROCM/bin/amdclang++"

python3 - "$STAGED_ROCM" <<'PY'
from pathlib import Path
import os
import subprocess
import sys

root = Path(sys.argv[1]).resolve()
# HIP ships a pair of Windows .bat forwarding aliases in the cross-built
# prefix. On Linux the targets do not exist (the corresponding entry points
# are the ELF hipcc/hipconfig scripts in /opt/rocm/bin). Remove only these two
# known, dangling Windows-only aliases from the staging copy.
windows_aliases = {
    "hip/bin/hipcc.bat": "../../bin/hipcc.bat",
    "hip/bin/hipconfig.bat": "../../bin/hipconfig.bat",
}
for rel, expected_target in windows_aliases.items():
    path = root / rel
    if path.is_symlink():
        target = os.readlink(path)
        resolved = (path.parent / target).resolve(strict=False)
        if target == expected_target and resolved == root / "bin" / Path(rel).name and not resolved.exists():
            path.unlink()
            print(f"Removed dangling Windows-only alias: {rel} -> {target}")

expected = {
    "bin/amdclang": "../llvm/bin/clang",
    "bin/amdclang++": "../llvm/bin/clang++",
}
for rel, target in expected.items():
    path = root / rel
    if not path.is_symlink() or os.readlink(path) != target:
        raise SystemExit(f"Bad staged symlink: {rel} -> {os.readlink(path) if path.is_symlink() else '(not a symlink)'}")

bad = []
broken = []
for directory, dirs, files in os.walk(root, followlinks=False):
    for name in dirs + files:
        path = Path(directory) / name
        if not path.is_symlink():
            continue
        target = os.readlink(path)
        if os.path.isabs(target):
            bad.append(f"{path.relative_to(root)} -> {target}")
            continue
        resolved = (path.parent / target).resolve(strict=False)
        if not resolved.is_relative_to(root):
            bad.append(f"{path.relative_to(root)} -> {target} (escapes prefix)")
        elif not resolved.exists():
            broken.append(f"{path.relative_to(root)} -> {target}")
if bad:
    raise SystemExit("Absolute or escaping symlinks remain:\n  " + "\n  ".join(bad))
if broken:
    raise SystemExit("Dangling relative symlinks found; inspect before packaging:\n  " + "\n  ".join(broken[:50]))

for rel in ("bin/hipcc", "bin/rocminfo", "llvm/bin/clang", "llvm/bin/clang++"):
    path = root / rel
    if not path.is_file():
        raise SystemExit(f"Missing staged payload file: {rel}")
    header = subprocess.check_output(["readelf", "-h", str(path)], text=True)
    if "ELF64" not in header or "AArch64" not in header:
        raise SystemExit(f"Not an AArch64 ELF executable: {rel}")
print("Staged ROCm prefix: relative symlinks contained; key binaries are ELF64 AArch64")
PY

log 'Creating compressed ROCm/HIP plus rocBLAS/hipBLAS payload.'
mkdir -p "$OVERLAY"
TMP_PAYLOAD="$PAYLOAD.tmp.$$"
trap 'rm -f "$TMP_PAYLOAD"' EXIT
tar -C "$STAGE" --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner -cf - opt/rocm | gzip -n > "$TMP_PAYLOAD"
python3 - "$TMP_PAYLOAD" <<'PY'
import sys, tarfile
path = sys.argv[1]
required = {
    "opt/rocm/bin/hipcc",
    "opt/rocm/bin/rocminfo",
    "opt/rocm/bin/amdclang",
    "opt/rocm/bin/amdclang++",
    "opt/rocm/llvm/bin/clang",
    "opt/rocm/llvm/bin/clang++",
    "opt/rocm/lib/libamdhip64.so",
    "opt/rocm/lib/libhsa-runtime64.so",
    "opt/rocm/lib/librocblas.so",
    "opt/rocm/lib/libhipblas.so",
}
with tarfile.open(path, "r:gz") as archive:
    names = set(archive.getnames())
    bad = []
    for name in names:
        parts = name.split("/")
        if name.startswith("/") or ".." in parts or not (name == "opt/rocm" or name.startswith("opt/rocm/")):
            bad.append(name)
    missing = sorted(required - names)
    if bad:
        raise SystemExit("Unsafe/unexpected archive paths: " + repr(sorted(bad)[:20]))
    if missing:
        raise SystemExit("Payload missing required entries: " + repr(missing))
print(f"Payload archive validated: {len(names)} entries")
PY
mv -f "$TMP_PAYLOAD" "$PAYLOAD"
trap - EXIT

log 'Installing the MI50 kernel extension, pinned RK3588 family override, 6.18 patch, and runtime support files.'
mkdir -p \
    "$USERPATCHES/config/sources/families" \
    "$USERPATCHES/extensions" \
    "$USERPATCHES/kernel/archive/rockchip64-6.18" \
    "$OVERLAY"

FAMILY_CONFIG="$USERPATCHES/config/sources/families/rockchip-rk3588.conf"
FAMILY_CONFIG_TMP="$FAMILY_CONFIG.tmp.$"
install -m 0644 "$FAMILY_CONFIG_SOURCE" "$FAMILY_CONFIG_TMP"
if [ -e "$FAMILY_CONFIG" ] || [ -L "$FAMILY_CONFIG" ]; then
    if [ -L "$FAMILY_CONFIG" ] || [ ! -f "$FAMILY_CONFIG" ]; then
        rm -f "$FAMILY_CONFIG_TMP"
        fail "Existing $FAMILY_CONFIG is not a regular file; refusing to replace it."
    fi
    if cmp -s "$FAMILY_CONFIG_TMP" "$FAMILY_CONFIG"; then
        rm -f "$FAMILY_CONFIG_TMP"
    else
        EXISTING_FAMILY_CONFIG_SHA=$(sha256sum "$FAMILY_CONFIG" | awk '{print $1}')
        # Exact family overrides this script installed for the previous pins
        # (Linux 6.18.67 and 6.18.68). Only these generated files may be replaced.
        if [ "$EXISTING_FAMILY_CONFIG_SHA" = '648ee10ebfee30a11eada962c6a2561c5730ae30b52c239ed13add645e4062a9' ] \
            || [ "$EXISTING_FAMILY_CONFIG_SHA" = '2498517b19765c0c7d9afdb01ea05e00b48f1de89a5df614b857e6d5640fa97a' ]; then
            log 'Migrating a recognized previous Linux 6.18 family override to the pinned Linux 6.18.70 override.'
            mv -f -- "$FAMILY_CONFIG_TMP" "$FAMILY_CONFIG"
        else
            rm -f "$FAMILY_CONFIG_TMP"
            fail "Existing $FAMILY_CONFIG differs from both the current pin and the recognized previous pin; inspect it before replacing."
        fi
    fi
else
    mv "$FAMILY_CONFIG_TMP" "$FAMILY_CONFIG"
fi
install -m 0644 "$MI50_REPO/armbian/extensions/mi50-amdgpu.sh" \
    "$USERPATCHES/extensions/mi50-amdgpu.sh"
install -m 0644 \
    "$MI50_REPO/patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch" \
    "$USERPATCHES/kernel/archive/rockchip64-6.18/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"

# Retired kernel-patch workarounds. Armbian 3342199 removed both the
# rk3588-1301 HDMI 2.0 scrambling series (which needed the rk3588-1302 MI50
# build fix on 6.18.68) and the CAN "make echo skb freeing safe" patch (already
# in Linux 6.18.68 and later, previously shadowed by an empty user patch). On
# Linux 6.18.70 the 1302 fix would reference a connector field that no longer
# exists. Refuse an Armbian ref that still ships either patch, and remove only
# the exact files an earlier preparation staged; anything else is a local edit.
KERNEL_USERPATCH_DIR="$USERPATCHES/kernel/archive/rockchip64-6.18"
for retired_core in \
    rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling.patch \
    general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex.patch; do
    if [ -e "$CLEAN/patch/kernel/archive/rockchip64-6.18/$retired_core" ]; then
        fail "Selected Armbian ref still ships $retired_core; this MI50 pin set expects Armbian 3342199 or later with Linux 6.18.70. Re-review the kernel patch stack before using an older Armbian ref."
    fi
done
RETIRED_HDMI_FIX="$KERNEL_USERPATCH_DIR/rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch"
if [ -e "$RETIRED_HDMI_FIX" ] || [ -L "$RETIRED_HDMI_FIX" ]; then
    if [ ! -f "$RETIRED_HDMI_FIX" ] || [ -L "$RETIRED_HDMI_FIX" ] \
        || [ "$(sha256sum "$RETIRED_HDMI_FIX" | awk '{print $1}')" != '9286401141eaf09f5dd6d055b74a8bfbe04c0539ca47afd95a6a0a1b4c25170d' ]; then
        fail "Existing $RETIRED_HDMI_FIX is not the exact retired MI50 HDMI build fix; inspect it before rebuilding."
    fi
    rm -f -- "$RETIRED_HDMI_FIX"
    log 'Removed the retired rk3588-1302 HDMI build fix staged by an earlier preparation.'
fi
RETIRED_CAN_OVERRIDE="$KERNEL_USERPATCH_DIR/general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex.patch"
if [ -e "$RETIRED_CAN_OVERRIDE" ] || [ -L "$RETIRED_CAN_OVERRIDE" ]; then
    if [ ! -f "$RETIRED_CAN_OVERRIDE" ] || [ -L "$RETIRED_CAN_OVERRIDE" ] || [ -s "$RETIRED_CAN_OVERRIDE" ]; then
        fail "Existing $RETIRED_CAN_OVERRIDE is not the empty override an earlier preparation staged; inspect it before rebuilding."
    fi
    rm -f -- "$RETIRED_CAN_OVERRIDE"
    log 'Removed the retired empty CAN patch override staged by an earlier preparation.'
fi
cp -a "$MI50_REPO/armbian/image/overlay/etc" "$OVERLAY/"
cp -a "$MI50_REPO/armbian/image/overlay/usr" "$OVERLAY/"

log 'Writing the Resolute MI50 image customizer.'
install -m 0755 "$MI50_REPO/armbian/image/overlay/mi50-customize-image-resolute.sh" \
    "$OVERLAY/mi50-customize-image.sh"

chmod 0755 "$OVERLAY/mi50-customize-image.sh"

bash -n "$OVERLAY/mi50-customize-image.sh"
bash -n "$OVERLAY/usr/local/sbin/mi50-set-power-cap"
bash -n "$OVERLAY/usr/local/sbin/mi50-add-users-to-gpu-groups"

log 'Installing a reproducible Armbian image profile.'
CONFIG="$USERPATCHES/config-mi50-resolute.conf"
TMP_CONFIG="$CONFIG.tmp.$$"
cat > "$TMP_CONFIG" <<'CONFIG'
# Clean Orange Pi 5 Plus + KDE Plasma + MI50 ROCm/HIP, rocBLAS and hipBLAS.
BOARD="orangepi5-plus"
BRANCH="current"
RELEASE="resolute"

BUILD_MINIMAL="no"
BUILD_DESKTOP="yes"
DESKTOP_ENVIRONMENT="kde-plasma"
DESKTOP_TIER="mid"
DESKTOP_ENVIRONMENT_CONFIG_NAME="config_base"
DESKTOP_APPGROUPS_SELECTED="desktop_tools internet multimedia"

KERNEL_CONFIGURE="no"
KERNEL_GIT="shallow"
ENABLE_EXTENSIONS="mi50-amdgpu"

# Keep Armbian's dynamic image sizing and leave an additional 2 GiB headroom.
EXTRA_ROOTFS_MIB_SIZE="2048"
CONFIG
if [ -e "$CONFIG" ]; then
    if ! cmp -s "$TMP_CONFIG" "$CONFIG"; then
        rm -f "$TMP_CONFIG"
        fail "Existing $CONFIG differs from the intended profile; inspect it before replacing."
    fi
    rm -f "$TMP_CONFIG"
else
    mv "$TMP_CONFIG" "$CONFIG"
fi

CUSTOMIZE="$USERPATCHES/customize-image.sh"
BEGIN_MARKER='# BEGIN mi50-arm Resolute core image integration'
END_MARKER='# END mi50-arm Resolute core image integration'
if [ ! -e "$CUSTOMIZE" ]; then
    cat > "$CUSTOMIZE" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail

# Armbian arguments: RELEASE LINUXFAMILY BOARD BUILD_DESKTOP
# BEGIN mi50-arm Resolute core image integration
if [ ! -x /tmp/overlay/mi50-customize-image.sh ]; then
  echo "mi50-arm: /tmp/overlay/mi50-customize-image.sh missing" >&2
  exit 1
fi
/tmp/overlay/mi50-customize-image.sh "$@"
# END mi50-arm Resolute core image integration
HOOK
elif ! grep -Fq "$BEGIN_MARKER" "$CUSTOMIZE"; then
    cat >> "$CUSTOMIZE" <<'HOOK'

# BEGIN mi50-arm Resolute core image integration
if [ ! -x /tmp/overlay/mi50-customize-image.sh ]; then
  echo "mi50-arm: /tmp/overlay/mi50-customize-image.sh missing" >&2
  exit 1
fi
/tmp/overlay/mi50-customize-image.sh "$@"
# END mi50-arm Resolute core image integration
HOOK
fi
chmod 0755 "$CUSTOMIZE"

DOWNSTREAM_BEGIN_MARKER='# BEGIN mi50-arm downstream image integration'
DOWNSTREAM_END_MARKER='# END mi50-arm downstream image integration'
DOWNSTREAM_BLOCK_TMP="$CLEAN/.mi50-downstream-block.tmp.${BASHPID}"
DOWNSTREAM_EXISTING_TMP="$CLEAN/.mi50-downstream-existing.tmp.${BASHPID}"
if [ "$MI50_DOWNSTREAM_ENABLED" -eq 1 ]; then
    DOWNSTREAM_CUSTOMIZER_NAME="mi50-downstream-${MI50_DOWNSTREAM_ID}-customize-image.sh"
    DOWNSTREAM_CUSTOMIZER="$OVERLAY/$DOWNSTREAM_CUSTOMIZER_NAME"
    stale_customizer=$(find "$OVERLAY" -maxdepth 1 -type f -name 'mi50-downstream-*-customize-image.sh' ! -name "$DOWNSTREAM_CUSTOMIZER_NAME" -print -quit)
    [ -z "$stale_customizer" ] || fail "A different downstream customizer is already staged: $stale_customizer"
    DOWNSTREAM_CUSTOMIZER_TMP="$DOWNSTREAM_CUSTOMIZER.tmp.${BASHPID}"
    cp -- "$MI50_DOWNSTREAM_HOOK_ABS" "$DOWNSTREAM_CUSTOMIZER_TMP"
    chmod 0755 "$DOWNSTREAM_CUSTOMIZER_TMP"
    staged_sha=$(sha256sum "$DOWNSTREAM_CUSTOMIZER_TMP" | awk '{print $1}')
    [ "$staged_sha" = "$MI50_DOWNSTREAM_HOOK_SHA256" ] || fail 'Staged downstream image customizer hash changed during copy.'
    mv -f -- "$DOWNSTREAM_CUSTOMIZER_TMP" "$DOWNSTREAM_CUSTOMIZER"

    cat > "$DOWNSTREAM_BLOCK_TMP" <<HOOK
$DOWNSTREAM_BEGIN_MARKER
# Source identity: $MI50_DOWNSTREAM_ID @ $MI50_DOWNSTREAM_COMMIT
DOWNSTREAM_CUSTOMIZER="/tmp/overlay/$DOWNSTREAM_CUSTOMIZER_NAME"
if [ ! -f "\$DOWNSTREAM_CUSTOMIZER" ]; then
  echo "mi50-arm: downstream customizer missing: \$DOWNSTREAM_CUSTOMIZER" >&2
  exit 1
fi
bash "\$DOWNSTREAM_CUSTOMIZER" "\$@"
$DOWNSTREAM_END_MARKER
HOOK
    begin_count=$(grep -Fc "$DOWNSTREAM_BEGIN_MARKER" "$CUSTOMIZE" || true)
    end_count=$(grep -Fc "$DOWNSTREAM_END_MARKER" "$CUSTOMIZE" || true)
    if [ "$begin_count" -eq 0 ] && [ "$end_count" -eq 0 ]; then
        {
            printf '\n'
            cat "$DOWNSTREAM_BLOCK_TMP"
        } >> "$CUSTOMIZE"
    elif [ "$begin_count" -eq 1 ] && [ "$end_count" -eq 1 ]; then
        awk -v begin="$DOWNSTREAM_BEGIN_MARKER" -v end="$DOWNSTREAM_END_MARKER" '
            $0 == begin { inside = 1; begins++ }
            inside { print }
            $0 == end { inside = 0; ends++ }
            END { if (begins != 1 || ends != 1 || inside) exit 2 }
        ' "$CUSTOMIZE" > "$DOWNSTREAM_EXISTING_TMP" \
          || fail 'Existing downstream image-hook block is malformed.'
        cmp -s "$DOWNSTREAM_BLOCK_TMP" "$DOWNSTREAM_EXISTING_TMP" \
          || fail 'Existing downstream image-hook block differs from the pinned downstream source; inspect the Armbian worktree before rebuilding.'
    else
        fail 'Downstream image-hook begin/end markers are duplicated or incomplete.'
    fi
    rm -f -- "$DOWNSTREAM_CUSTOMIZER_TMP" "$DOWNSTREAM_BLOCK_TMP" "$DOWNSTREAM_EXISTING_TMP"
    log "Staged downstream layer $MI50_DOWNSTREAM_ID at $MI50_DOWNSTREAM_COMMIT."

    if [ -n "${MI50_DOWNSTREAM_PAYLOAD_NAME:-}" ]; then
        DOWNSTREAM_PAYLOAD_NAME="mi50-downstream-payload-$MI50_DOWNSTREAM_PAYLOAD_NAME"
        DOWNSTREAM_PAYLOAD="$OVERLAY/$DOWNSTREAM_PAYLOAD_NAME"
        if [ -e "$DOWNSTREAM_PAYLOAD" ] || [ -L "$DOWNSTREAM_PAYLOAD" ]; then
            if [ ! -f "$DOWNSTREAM_PAYLOAD" ] || [ -L "$DOWNSTREAM_PAYLOAD" ]; then
                fail "Existing downstream payload destination is not a regular file: $DOWNSTREAM_PAYLOAD"
            fi
        fi
        stale_payload=$(find "$OVERLAY" -mindepth 1 -maxdepth 1 -name 'mi50-downstream-payload-*' ! -name "$DOWNSTREAM_PAYLOAD_NAME" -print -quit)
        [ -z "$stale_payload" ] || fail "A different downstream payload is already staged: $stale_payload"
        DOWNSTREAM_PAYLOAD_TMP="$DOWNSTREAM_PAYLOAD.tmp.${BASHPID}"
        cp -- "$MI50_DOWNSTREAM_PAYLOAD_ABS" "$DOWNSTREAM_PAYLOAD_TMP"
        chmod 0644 "$DOWNSTREAM_PAYLOAD_TMP"
        staged_payload_sha=$(sha256sum "$DOWNSTREAM_PAYLOAD_TMP" | awk '{print $1}')
        [ "$staged_payload_sha" = "$MI50_DOWNSTREAM_PAYLOAD_SHA256" ] || fail 'Staged downstream payload hash changed during copy.'
        mv -f -- "$DOWNSTREAM_PAYLOAD_TMP" "$DOWNSTREAM_PAYLOAD"
        rm -f -- "$DOWNSTREAM_PAYLOAD_TMP"
        log "Staged downstream payload $MI50_DOWNSTREAM_PAYLOAD_NAME ($MI50_DOWNSTREAM_PAYLOAD_SHA256)."
    else
        stale_payload=$(find "$OVERLAY" -mindepth 1 -maxdepth 1 -name 'mi50-downstream-payload-*' -print -quit)
        [ -z "$stale_payload" ] || fail "A downstream payload remains staged without a pinned payload source: $stale_payload"
    fi
else
    stale_customizer=$(find "$OVERLAY" -maxdepth 1 -type f -name 'mi50-downstream-*-customize-image.sh' -print -quit)
    [ -z "$stale_customizer" ] || fail "A downstream customizer remains staged without a pinned downstream source: $stale_customizer"
    stale_payload=$(find "$OVERLAY" -mindepth 1 -maxdepth 1 -name 'mi50-downstream-payload-*' -print -quit)
    [ -z "$stale_payload" ] || fail "A downstream payload remains staged without a pinned downstream source: $stale_payload"
    begin_count=$(grep -Fc "$DOWNSTREAM_BEGIN_MARKER" "$CUSTOMIZE" || true)
    end_count=$(grep -Fc "$DOWNSTREAM_END_MARKER" "$CUSTOMIZE" || true)
    if [ "$begin_count" -ne 0 ] || [ "$end_count" -ne 0 ]; then
        fail 'A previous downstream image layer remains in this Armbian worktree, but no downstream source was supplied. Use a fresh isolated Armbian worktree or supply the exact pinned downstream layer.'
    fi
fi

log 'Validating installed profile, hooks, family override, extension, patch, and payload.'
grep -Fqx 'RELEASE="resolute"' "$CONFIG"
grep -Fqx 'ENABLE_EXTENSIONS="mi50-amdgpu"' "$CONFIG"
grep -Fq "$BEGIN_MARKER" "$CUSTOMIZE"
grep -Fq "$END_MARKER" "$CUSTOMIZE"
test -x "$OVERLAY/mi50-customize-image.sh"
if [ "$MI50_DOWNSTREAM_ENABLED" -eq 1 ]; then
    test -x "$OVERLAY/mi50-downstream-${MI50_DOWNSTREAM_ID}-customize-image.sh"
    test -s "$OVERLAY/mi50-downstream-${MI50_DOWNSTREAM_ID}-customize-image.sh"
    [ "$(sha256sum "$OVERLAY/mi50-downstream-${MI50_DOWNSTREAM_ID}-customize-image.sh" | awk '{print $1}')" = "$MI50_DOWNSTREAM_HOOK_SHA256" ]
    grep -Fq "$DOWNSTREAM_BEGIN_MARKER" "$CUSTOMIZE"
    grep -Fq "$DOWNSTREAM_END_MARKER" "$CUSTOMIZE"
    if [ -n "${MI50_DOWNSTREAM_PAYLOAD_NAME:-}" ]; then
        test -f "$OVERLAY/mi50-downstream-payload-$MI50_DOWNSTREAM_PAYLOAD_NAME"
        test ! -L "$OVERLAY/mi50-downstream-payload-$MI50_DOWNSTREAM_PAYLOAD_NAME"
        test -s "$OVERLAY/mi50-downstream-payload-$MI50_DOWNSTREAM_PAYLOAD_NAME"
        [ "$(sha256sum "$OVERLAY/mi50-downstream-payload-$MI50_DOWNSTREAM_PAYLOAD_NAME" | awk '{print $1}')" = "$MI50_DOWNSTREAM_PAYLOAD_SHA256" ]
    fi
fi
test -s "$PAYLOAD"
test -s "$USERPATCHES/extensions/mi50-amdgpu.sh"
cmp -s "$FAMILY_CONFIG_SOURCE" "$FAMILY_CONFIG"
grep -Fqx '    declare -g KERNELBRANCH="commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07"' "$FAMILY_CONFIG"
test -s "$USERPATCHES/kernel/archive/rockchip64-6.18/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"
test ! -e "$RETIRED_HDMI_FIX" && test ! -L "$RETIRED_HDMI_FIX"
test ! -e "$RETIRED_CAN_OVERRIDE" && test ! -L "$RETIRED_CAN_OVERRIDE"

printf '\n=== READY: ISOLATED ARMBIAN MI50 IMAGE PROFILE ===\n'
printf 'Armbian checkout: %s\n' "$CLEAN"
printf 'Armbian revision:  %s\n' "$(git -C "$CLEAN" rev-parse --short HEAD)"
printf 'MI50 source:       %s\n' "$MI50_REPO"
printf 'ROCm source prefix:%s\n' "$PREFIX"
printf 'Payload archive:   %s\n' "$PAYLOAD"
printf 'Payload SHA256:    %s\n' "$(sha256sum "$PAYLOAD" | awk '{print $1}')"
printf 'Image hook:        %s\n' "$OVERLAY/mi50-customize-image.sh"
printf 'Image profile:     %s\n' "$CONFIG"
printf 'Config profile:    %s\n' "$CONFIG"
printf 'Kernel patch dir:  %s\n' "$USERPATCHES/kernel/archive/rockchip64-6.18"
printf 'Kernel family config: %s\n' "$FAMILY_CONFIG"
printf 'Kernel source ref: %s\n' "commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07"
printf 'Kernel family config SHA256: %s\n' "$(sha256sum "$FAMILY_CONFIG" | awk '{print $1}')"
printf '\nNext build command (run manually after reviewing the profile):\n'
printf '  cd %q && ./compile.sh mi50-resolute PREFER_DOCKER=yes\n' "$CLEAN"