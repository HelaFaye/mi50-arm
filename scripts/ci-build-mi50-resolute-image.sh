#!/usr/bin/env bash
set -Eeuo pipefail

# CI entrypoint for the persistent, self-hosted MI50 image builder.
# Usage: ci-build-mi50-resolute-image.sh rocm|image|patch

fail() { printf '[mi50-ci] ERROR: %s\n' "$*" >&2; exit 1; }
log()  { printf '\n[mi50-ci] %s\n' "$*"; }

prefix_inputs_sha() {
  python3 "$REPO_ROOT/scripts/mi50-prefix-provenance.py" digest \
    --version 2 --source-root "$REPO_ROOT"
}

MODE=${1:-}
case "$MODE" in rocm|image|patch) ;; *) fail "Usage: $0 rocm|image|patch" ;; esac

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$REPO_ROOT/scripts/mi50-docker-storage.sh"
source "$REPO_ROOT/scripts/mi50-downstream-layer.sh"
# shellcheck source=scripts/mi50-retired-kernel-patches.sh
source "$REPO_ROOT/scripts/mi50-retired-kernel-patches.sh"
if [ "$MODE" = image ]; then
  mi50_validate_downstream_layer || fail 'Downstream image-layer validation failed.'
else
  MI50_DOWNSTREAM_ENABLED=0
  export MI50_DOWNSTREAM_ENABLED
fi
BUILDER_ROOT=${MI50_BUILDER_ROOT:-/mnt/mi50-builder}
ARMBIAN_REF=${MI50_ARMBIAN_REF:-3342199060c4d79079e2bca39b31ef089697429a}
ROCM_VER=${MI50_ROCM_VER:-6.3.3}
KERNEL_SOURCE_REF=commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07
# SHA-256 of the exact Linux 6.18.67, 6.18.68 and 6.18.70 (core 860b28c) family overrides previously
# installed by this builder. Only these known generated files may be migrated.
LEGACY_FAMILY_CONFIG_SHA256S="648ee10ebfee30a11eada962c6a2561c5730ae30b52c239ed13add645e4062a9 2498517b19765c0c7d9afdb01ea05e00b48f1de89a5df614b857e6d5640fa97a 038c2ed2b7a058366ed782bf59d06607ab0ebfe7d409743cd1b9c726b366a147"
KERNEL_FAMILY_CONFIG_REL=userpatches/config/sources/families/rockchip-rk3588.conf
BUILD_JOBS=${MI50_BUILD_JOBS:-4}
LLVM_JOBS=${MI50_LLVM_JOBS:-4}

case "$ARMBIAN_REF" in
  ''|-*|*[!A-Za-z0-9._/-]*) fail "Invalid MI50_ARMBIAN_REF: $ARMBIAN_REF" ;;
esac
case "$ROCM_VER" in
  ''|*[!0-9.]*) fail "Invalid MI50_ROCM_VER: $ROCM_VER" ;;
esac
for value in "$BUILD_JOBS" "$LLVM_JOBS"; do
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || fail "Build parallelism must be a positive integer: $value"
done

[ -d "$BUILDER_ROOT" ] || fail "Builder storage directory does not exist: $BUILDER_ROOT"
[ -w "$BUILDER_ROOT" ] || fail "Builder storage is not writable by the runner user: $BUILDER_ROOT"

# The cross-build and Armbian kernel/rootfs build are deliberately not routed
# to standard GitHub-hosted runners: the finished raw image alone is 15.59 GiB.
FREE_KB=$(df -Pk "$BUILDER_ROOT" | awk 'NR == 2 {print $4}')
[ -n "$FREE_KB" ] || fail "Could not determine free space for $BUILDER_ROOT"
MIN_FREE_GIB=120
if [ "$MODE" = image ]; then
  # The ROCm prefix already occupies this workspace. Keep the upstream
  # Armbian container-build baseline available for image assembly.
  MIN_FREE_GIB=50
elif [ "$MODE" = patch ]; then
  # Patch-only validation reuses existing Armbian source trees and needs no image/prefix space.
  MIN_FREE_GIB=10
fi
MIN_FREE_KB=$((MIN_FREE_GIB * 1024 * 1024))
if [ "$FREE_KB" -lt "$MIN_FREE_KB" ]; then
  fail "Need at least $MIN_FREE_GIB GiB free on $BUILDER_ROOT for mode '$MODE'; found $((FREE_KB / 1024 / 1024)) GiB"
fi

[ "$(uname -m)" = x86_64 ] || fail "The ROCm cross-build requires an x86_64 host; found $(uname -m)"
MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
if ! [[ "$MEM_KB" =~ ^[0-9]+$ ]] || (( MEM_KB < 24 * 1024 * 1024 )); then
  fail 'Need at least 24 GiB RAM for ROCm/LLVM and Armbian builds'
fi
COMMON_TOOLS=(git python3 readelf findmnt tar patch sha256sum file stat)
case "$MODE" in
  rocm)
    MODE_TOOLS=(clang clang++ ld.lld llvm-objcopy llvm-strip cmake ninja pkg-config)
    ;;
  image)
    MODE_TOOLS=(zstd fdisk blkid losetup mount umount mountpoint split docker sudo)
    ;;
  patch)
    MODE_TOOLS=(docker sudo mount umount mountpoint)
    ;;
esac
for cmd in "${COMMON_TOOLS[@]}" "${MODE_TOOLS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing $MODE-mode builder prerequisite: $cmd"
done

if [ "$MODE" = rocm ]; then
  command -v mmdebstrap >/dev/null 2>&1 || command -v debootstrap >/dev/null 2>&1 || fail 'Missing ARM64 sysroot bootstrap tool (mmdebstrap or debootstrap)'
  command -v qemu-aarch64-static >/dev/null 2>&1 || command -v qemu-aarch64 >/dev/null 2>&1 || fail 'Missing QEMU AArch64 user-mode emulator (qemu-aarch64-static or qemu-aarch64)'

  grep -qi amdgpu < <(clang --print-targets 2>/dev/null) || fail 'Host clang has no AMDGPU backend'
  printf '.text\n' | clang -x assembler -target amdgcn-amd-amdhsa -mcpu=gfx906 -c - -o /dev/null \
    || fail 'Host clang cannot assemble gfx906 AMDGPU input'
else
  command -v sudo >/dev/null 2>&1 || fail 'sudo is required for Armbian image build and read-only image inspection'
  command -v docker >/dev/null 2>&1 || fail 'Docker Engine is required for the supported containerized Armbian build'
  mi50_check_docker_storage "$BUILDER_ROOT" "$MODE"
  if [ "$MODE" = image ]; then
    sudo -n losetup --version >/dev/null 2>&1 || fail 'Refresh sudo authorization before image build (sudo -v); losetup check failed'
  fi
  sudo -n mount --version >/dev/null 2>&1 || fail 'Refresh sudo authorization before Armbian temporary mount (sudo -v); mount check failed'
  sudo -n umount --version >/dev/null 2>&1 || fail 'Refresh sudo authorization before image build (sudo -v); umount check failed'
fi

AREA="$BUILDER_ROOT/ArmbianOPi5P"
ARMBIAN_BUILD="$AREA/build"
CLEAN="$AREA/build-mi50-clean"
WORK_ROOT="$ARMBIAN_BUILD/cache/mi50-arm64-cross"
mkdir -p "$AREA"

update_armbian_checkout() {
  local path=$1
  if [ ! -e "$path" ]; then
    log "Cloning Armbian build framework into $path"
    git clone --filter=blob:none --no-checkout https://github.com/armbian/build.git "$path"
  elif [ ! -d "$path/.git" ]; then
    fail "Refusing to use non-Git Armbian path: $path"
  fi

  local index_path
  index_path=$(git -C "$path" rev-parse --path-format=absolute --git-path index)
  if [ ! -s "$index_path" ]; then
    # A previous invocation may have stopped after "git clone --no-checkout".
    # That state has no index and no populated work tree; ordinary diff checks
    # misclassify every committed path as a staged deletion. Only hydrate this
    # exact empty state. Never overwrite files found beside .git.
    local worktree_entry
    worktree_entry=$(find "$path" -mindepth 1 -maxdepth 1 ! -name .git -print -quit)
    [ -z "$worktree_entry" ] || fail "Armbian checkout has no Git index but its work tree is not empty; refusing to overwrite: $path"
    log "Recognized an interrupted --no-checkout clone; hydrating it now."
  else
    if ! git -C "$path" diff --quiet || ! git -C "$path" diff --cached --quiet; then
      fail "Tracked modifications exist in dedicated Armbian checkout: $path"
    fi
  fi
  git -C "$path" fetch --depth 1 origin "$ARMBIAN_REF"
  git -C "$path" checkout --detach --force FETCH_HEAD
  git -C "$path" reset --hard FETCH_HEAD
  local actual
  actual=$(git -C "$path" rev-parse HEAD)
  log "Armbian source $path pinned to $actual"
  [ -z "$(git -C "$path" status --porcelain --untracked-files=no)" ] || fail "Tracked Armbian checkout is dirty: $path"
}

# Armbian's .log.ans files carry ANSI colour codes inside the values the
# checks look for (for example KERNELBRANCH^[[0m=^[[0;34m'^[[1;34mcommit:...),
# so every log check reads a plain-text copy written next to the log.
plain_log() {
  local text="$1.mi50.txt"
  sed 's/\x1b\[[0-9;]*m//g' "$1" > "$text" || fail "Could not read Armbian log: $1"
  printf '%s\n' "$text"
}

IMAGE_TMP_PATCH="$REPO_ROOT/armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"
IMAGE_TMP_PATH="$CLEAN/.tmp"
IMAGE_TMP_PATCH_APPLIED=0
IMAGE_TMPFS_MOUNTED=0
# Backing for Armbian's .tmp. Armbian creates the whole image file there
# (about 16 GiB for the Resolute KDE profile), so the default is a sparse ext4
# file on the builder filesystem; a RAM tmpfs of that size does not fit next to
# Armbian's own in-RAM rootfs on a typical builder. tmpfs remains selectable.
IMAGE_TMP_BACKING=${MI50_ARMBIAN_TMP_BACKING:-disk}
IMAGE_TMP_DISK="$AREA/armbian-tmp.ext4"

cleanup_image_tmp_mount() {
  local cleanup_status=0
  if [ "$IMAGE_TMPFS_MOUNTED" -eq 1 ]; then
    if mountpoint -q "$IMAGE_TMP_PATH"; then
      log "Unmounting the dedicated Armbian .tmp $IMAGE_TMP_BACKING workspace."
      if sudo -n umount "$IMAGE_TMP_PATH"; then
        IMAGE_TMPFS_MOUNTED=0
      elif [ -t 0 ] && [ -t 2 ] && ! sudo -n true >/dev/null 2>&1; then
        log "Sudo authorization expired; refreshing it for temporary workspace cleanup."
        if sudo -v && sudo -n umount "$IMAGE_TMP_PATH"; then
          IMAGE_TMPFS_MOUNTED=0
        else
          printf '[mi50-ci] WARNING: Could not unmount temporary Armbian workspace: %s\n' "$IMAGE_TMP_PATH" >&2
          cleanup_status=1
        fi
      else
        printf '[mi50-ci] WARNING: Could not unmount temporary Armbian workspace: %s\n' "$IMAGE_TMP_PATH" >&2
        cleanup_status=1
      fi
    else
      IMAGE_TMPFS_MOUNTED=0
    fi
  fi
  # The disk backing holds only scratch data; remove it once nothing mounts it.
  if [ "$IMAGE_TMPFS_MOUNTED" -eq 0 ] && [ "$IMAGE_TMP_BACKING" = disk ] && [ -f "$IMAGE_TMP_DISK" ] \
    && ! grep -q . < <(losetup -j "$IMAGE_TMP_DISK" 2>/dev/null); then
    rm -f -- "$IMAGE_TMP_DISK" || cleanup_status=1
  fi
  # Do not reverse the Docker bind-mount compatibility patch while the
  # tmpfs is still mounted. The EXIT trap may retry cleanup; preserving the
  # source patch keeps that retry and manual recovery safe.
  if [ "$IMAGE_TMPFS_MOUNTED" -eq 0 ] && [ "$IMAGE_TMP_PATCH_APPLIED" -eq 1 ]; then
    if git -C "$CLEAN" apply --unidiff-zero --reverse --check "$IMAGE_TMP_PATCH" >/dev/null 2>&1; then
      if git -C "$CLEAN" apply --unidiff-zero --reverse "$IMAGE_TMP_PATCH"; then
        IMAGE_TMP_PATCH_APPLIED=0
      else
        printf '[mi50-ci] WARNING: Could not reverse the isolated Armbian .tmp mount patch.\n' >&2
        cleanup_status=1
      fi
    else
      printf '[mi50-ci] WARNING: Armbian mountpoint source no longer matches the applied compatibility patch; leaving it for inspection.\n' >&2
      cleanup_status=1
    fi
  elif [ "$IMAGE_TMPFS_MOUNTED" -eq 1 ] && [ "$IMAGE_TMP_PATCH_APPLIED" -eq 1 ]; then
    printf '[mi50-ci] WARNING: Leaving the Armbian .tmp source patch applied because its tmpfs is still mounted.\n' >&2
    cleanup_status=1
  fi
  return "$cleanup_status"
}

prepare_image_tmpfs() {
  log "Preparing a dedicated executable/device-capable $IMAGE_TMP_BACKING workspace for Armbian's .tmp Docker bind mount."
  local tmpfs_size=${MI50_ARMBIAN_TMPFS_SIZE:-4G}
  local disk_size=${MI50_ARMBIAN_TMP_DISK_SIZE:-48G}
  case "$IMAGE_TMP_BACKING" in
    tmpfs)
      [[ "$tmpfs_size" =~ ^[1-9][0-9]*[KMG]$ ]] || fail "MI50_ARMBIAN_TMPFS_SIZE must be a positive integer followed by K, M, or G; found: $tmpfs_size" ;;
    disk)
      [[ "$disk_size" =~ ^[1-9][0-9]*G$ ]] || fail "MI50_ARMBIAN_TMP_DISK_SIZE must be a positive integer followed by G; found: $disk_size"
      command -v mkfs.ext4 >/dev/null 2>&1 || fail 'mkfs.ext4 is required for the disk-backed Armbian .tmp workspace' ;;
    *) fail "MI50_ARMBIAN_TMP_BACKING must be disk or tmpfs; found: $IMAGE_TMP_BACKING" ;;
  esac
  mkdir -p "$IMAGE_TMP_PATH"
  mountpoint -q "$IMAGE_TMP_PATH" && fail "Refusing to cover an existing mount at $IMAGE_TMP_PATH"
  local tmp_entry
  tmp_entry=$(find "$IMAGE_TMP_PATH" -mindepth 1 -maxdepth 1 -print -quit)
  [ -z "$tmp_entry" ] || fail "Refusing to hide existing files in Armbian .tmp: $IMAGE_TMP_PATH"
  if [ "$IMAGE_TMP_BACKING" = disk ]; then
    # A fresh scratch filesystem each run: sparse, so it uses only what Armbian writes.
    if [ -e "$IMAGE_TMP_DISK" ] || [ -L "$IMAGE_TMP_DISK" ]; then
      if [ ! -f "$IMAGE_TMP_DISK" ] || [ -L "$IMAGE_TMP_DISK" ]; then
        fail "Refusing to replace non-regular path: $IMAGE_TMP_DISK"
      fi
      if grep -q . < <(losetup -j "$IMAGE_TMP_DISK" 2>/dev/null); then
        fail "Scratch image is still attached to a loop device: $IMAGE_TMP_DISK"
      fi
      rm -f -- "$IMAGE_TMP_DISK"
    fi
    truncate -s "$disk_size" "$IMAGE_TMP_DISK" || fail "Could not create the sparse Armbian .tmp image: $IMAGE_TMP_DISK"
    mkfs.ext4 -q -F -m 0 -L mi50-armbian-tmp "$IMAGE_TMP_DISK" || fail "Could not format the Armbian .tmp image: $IMAGE_TMP_DISK"
    sudo -n mount -o loop,dev,exec,nosuid "$IMAGE_TMP_DISK" "$IMAGE_TMP_PATH" || fail "Could not mount the disk-backed Armbian .tmp at $IMAGE_TMP_PATH"
    IMAGE_TMPFS_MOUNTED=1
    sudo -n chmod 1777 "$IMAGE_TMP_PATH" || fail "Could not set mode 1777 on the disk-backed Armbian .tmp"
    # This mount holds a loop device. Armbian's Docker launcher passes through
    # only the /dev/loop* nodes that exist on the host when the container
    # starts, and inside it a loop device the kernel creates later has no node
    # ("device node /dev/loopN is lost"). losetup -f makes the kernel create a
    # free loop device now, before Armbian launches.
    local free_loop
    free_loop=$(sudo -n losetup -f) || fail 'Could not find or create a free loop device for Armbian after mounting .tmp'
    [ -b "$free_loop" ] || fail "Free loop device has no host node: $free_loop"
    log "Free loop device for Armbian's image: $free_loop"
    tmpfs_size=$disk_size
  else
    sudo -n mount -t tmpfs -o "size=$tmpfs_size,mode=1777,dev,exec,nosuid" tmpfs "$IMAGE_TMP_PATH" || fail "Could not mount the dedicated Armbian .tmp tmpfs at $IMAGE_TMP_PATH"
    IMAGE_TMPFS_MOUNTED=1
  fi
  local tmpfs_options
  tmpfs_options=$(findmnt -T "$IMAGE_TMP_PATH" --output OPTIONS --raw --notruncate --noheadings) || fail "Could not inspect the dedicated Armbian .tmp tmpfs."
  case "$tmpfs_options" in
    *nodev*|*noexec*) fail "Armbian .tmp tmpfs did not retain dev+exec mount options: $tmpfs_options" ;;
  esac
  log "Armbian .tmp $IMAGE_TMP_BACKING workspace mounted with safe isolated options ($tmpfs_size): $tmpfs_options"
}

update_armbian_checkout "$ARMBIAN_BUILD"
if [ "$MODE" = image ] || [ "$MODE" = patch ]; then
  # update_armbian_checkout clones the isolated checkout on a first build and
  # refuses an existing non-Git path, so it must not be required beforehand.
  update_armbian_checkout "$CLEAN"
  [ -s "$IMAGE_TMP_PATCH" ] || fail "Armbian .tmp mount compatibility patch is missing: $IMAGE_TMP_PATCH"
  log 'Applying the pinned Armbian Docker .tmp mount compatibility patch.'
  git -C "$CLEAN" apply --unidiff-zero --check "$IMAGE_TMP_PATCH" || fail "Armbian .tmp patch does not apply cleanly to selected ref $ARMBIAN_REF."
  git -C "$CLEAN" apply --unidiff-zero "$IMAGE_TMP_PATCH"
  IMAGE_TMP_PATCH_APPLIED=1
  trap 'cleanup_image_tmp_mount || printf "[mi50-ci] WARNING: image workspace cleanup was incomplete.\n" >&2' EXIT
fi



if [ "$MODE" = patch ]; then
  FAMILY_CONFIG_SOURCE="$REPO_ROOT/armbian/config/sources/families/rockchip-rk3588.conf"
  [ -s "$FAMILY_CONFIG_SOURCE" ] || fail "Pinned RK3588 family config is missing: $FAMILY_CONFIG_SOURCE"
  FAMILY_CONFIG_REL="$KERNEL_FAMILY_CONFIG_REL"
  FAMILY_CONFIG="$CLEAN/$FAMILY_CONFIG_REL"
  mkdir -p "$(dirname "$FAMILY_CONFIG")"
  FAMILY_CONFIG_TMP="$FAMILY_CONFIG.tmp.$$"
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
      if [[ " $LEGACY_FAMILY_CONFIG_SHA256S " == *" $EXISTING_FAMILY_CONFIG_SHA "* ]]; then
        log "Migrating a recognized previous Linux 6.18 family override to the pinned Linux 6.18.70 override."
        mv -f -- "$FAMILY_CONFIG_TMP" "$FAMILY_CONFIG"
      else
        rm -f "$FAMILY_CONFIG_TMP"
        fail "Existing $FAMILY_CONFIG differs from both the current pin and the recognized previous pin; refusing to overwrite."
      fi
    fi
  else
    mv "$FAMILY_CONFIG_TMP" "$FAMILY_CONFIG"
  fi
  grep -Fqx "    declare -g KERNELBRANCH=\"$KERNEL_SOURCE_REF\"" "$FAMILY_CONFIG" \
    || fail "RK3588 family config does not pin Linux 6.18.70: $FAMILY_CONFIG"

  USERPATCH_KERNEL_DIR="$CLEAN/userpatches/kernel/archive/rockchip64-6.18"
  CORE_CAN_DIR="$CLEAN/patch/kernel/archive/rockchip64-6.18"
  # Armbian 3342199 dropped the CAN patch Linux 6.18.68+ already contains and
  # the rk3588-1301 HDMI series, so no empty user override may shadow anything.
  # A builder worktree prepared for the previous pin still holds the retired
  # CAN override and HDMI fix; retire the exact copies before checking.
  mi50_retire_kernel_userpatches "$CLEAN" "$USERPATCH_KERNEL_DIR"
  if [ -d "$USERPATCH_KERNEL_DIR" ]; then
    mapfile -t EMPTY_OVERRIDES < <(find "$USERPATCH_KERNEL_DIR" -maxdepth 1 -type f -size 0c -printf '%f\n' | LC_ALL=C sort)
    [ "${#EMPTY_OVERRIDES[@]}" -eq 0 ] || fail "Unexpected empty kernel patch override(s) in $USERPATCH_KERNEL_DIR: ${EMPTY_OVERRIDES[*]}"
  fi
  for retired_core in general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex.patch rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling.patch; do
    [ ! -e "$CORE_CAN_DIR/$retired_core" ] || fail "Selected Armbian ref still ships $retired_core; re-review the patch stack for Linux 6.18.70."
  done
  for patch_family in general-can-4 general-can-5 general-can-6; do
    grep -q . < <(find "$CORE_CAN_DIR" -maxdepth 1 -type f -name "$patch_family-*.patch" -print -quit) \
      || fail "Expected Armbian CAN patch family entry is missing: $patch_family"
  done

  prepare_image_tmpfs
  log "Running Armbian's noninteractive kernel-patches-to-git action only; this does not compile the kernel or build an image."
  (
    cd "$CLEAN"
    ./compile.sh BOARD=orangepi5-plus BRANCH=current RELEASE=resolute KERNEL_GIT=shallow \
      kernel-patches-to-git PUSH_TO_GITHUB= PUSH_TO_REPO= PREFER_DOCKER=yes
  )
  cleanup_image_tmp_mount
  trap - EXIT

  PATCH_LOG=$(find "$CLEAN/output/logs" -maxdepth 1 -type f -name 'log-kernel-patches-to-git-*.log.ans' \
    -printf '%T@ %p\n' 2>/dev/null | sort -nr | sed -n '1p' | cut -d ' ' -f 2-)
  if [ -z "$PATCH_LOG" ] || [ ! -f "$PATCH_LOG" ]; then
    fail "Armbian kernel-patches-to-git log not found under $CLEAN/output/logs"
  fi
  python3 "$REPO_ROOT/scripts/verify-armbian-kernel-patch-log.py" \
    --log "$PATCH_LOG" \
    --family-config "$FAMILY_CONFIG_REL" \
    --kernel-source "$KERNEL_SOURCE_REF"

  log "PASS: Armbian kernel patch stack applied without compilation or image assembly."
  log "Kernel source: $KERNEL_SOURCE_REF"
  log "Family config: $FAMILY_CONFIG_REL ($(sha256sum "$FAMILY_CONFIG" | awk '{print $1}'))"
  log "Patch log: $PATCH_LOG"
  sha256sum "$PATCH_LOG"
  exit 0
fi

if [ "$MODE" = rocm ]; then
  PREFIX_INPUTS_SHA=$(prefix_inputs_sha)
  log "Building the pinned ROCm $ROCM_VER ARM64 core prefix (inputs $PREFIX_INPUTS_SHA)"
  export WORK_ROOT ROCM_VER
  export CROSS_COMPILER=clang
  export JOBS="$BUILD_JOBS"
  export LLVM_JOBS
  export LINK_JOBS=1
  export SKIP_QEMU_SMOKE=0
  bash "$REPO_ROOT/scripts/build-rocm-arm64-cross.sh"

  for rel in bin/hipcc bin/rocminfo llvm/bin/clang llvm/bin/clang++; do
    path="$WORK_ROOT/target-rocm/$rel"
    [ -x "$path" ] || fail "Cross-build did not produce executable: $path"
    grep -q 'Machine:.*AArch64' < <(readelf -h "$path") || fail "Cross-build output is not AArch64: $path"
  done
  for rel in lib/librocblas.so lib/libhipblas.so; do
    path="$WORK_ROOT/target-rocm/$rel"
    [ -e "$path" ] || fail "Cross-build did not produce library: $path"
    grep -q 'Machine:.*AArch64' < <(readelf -h "$path") || fail "Cross-build library is not AArch64: $path"
  done
  if ! compgen -G "$WORK_ROOT/target-rocm/lib/rocblas/library/*gfx906*" >/dev/null; then
    fail "Cross-build rocBLAS has no gfx906 Tensile kernels"
  fi

  # prepare-mi50-resolute-image.sh is intentionally idempotent for repeated
  # image-only builds. A freshly rebuilt prefix must invalidate that cached
  # staging copy or the next image job could package the previous ROCm build.
  STAGE="$AREA/mi50-resolute-stage"
  if [ -e "$STAGE" ] || [ -L "$STAGE" ]; then
    if [ ! -d "$STAGE" ] || [ -L "$STAGE" ]; then
      fail "Refusing to remove a non-directory or symlink staging path: $STAGE"
    fi
    log "Invalidating stale image staging tree after successful ROCm rebuild: $STAGE"
    rm -rf -- "$STAGE"
  fi
  printf 'ROCM_VER=%s\nPREFIX_INPUTS_SHA_VERSION=2\nPREFIX_INPUTS_SHA=%s\nMI50_REPO_SHA=%s\nARMBIAN_REF=%s\n' \
    "$ROCM_VER" "$PREFIX_INPUTS_SHA" "$(git -C "$REPO_ROOT" rev-parse HEAD)" "$ARMBIAN_REF" \
    > "$WORK_ROOT/.mi50-ci-prefix-manifest"
  log "ROCm ARM64 core prefix verified at $WORK_ROOT/target-rocm"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '\n## MI50 ROCm ARM64 prefix build\n\n'
      printf '%s\n' "- ROCm source tag: \`$ROCM_VER\`"
      printf '%s\n' "- Prefix: \`$WORK_ROOT/target-rocm\`"
      printf '%s\n' "- Armbian reference: \`$ARMBIAN_REF\`"
      printf '%s\n' "- Prefix disk usage: \`$(du -sh "$WORK_ROOT/target-rocm" | awk '{print $1}')\`"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 0
fi

PREFIX="$WORK_ROOT/target-rocm"
[ -x "$PREFIX/bin/hipcc" ] || fail "Cached ROCm prefix missing: $PREFIX/bin/hipcc; run workflow with rebuild_rocm=true"
[ -x "$PREFIX/bin/rocminfo" ] || fail "Cached ROCm prefix missing: $PREFIX/bin/rocminfo; run workflow with rebuild_rocm=true"
PREFIX_MANIFEST="$WORK_ROOT/.mi50-ci-prefix-manifest"
[ -s "$PREFIX_MANIFEST" ] || fail "ROCm prefix provenance manifest missing: $PREFIX_MANIFEST; run workflow with rebuild_rocm=true"
MI50_PREFIX_PROVENANCE_ARGS=(
  verify
  --manifest "$PREFIX_MANIFEST"
  --source-root "$REPO_ROOT"
  --rocm-version "$ROCM_VER"
  --armbian-ref "$ARMBIAN_REF"
)
if [ -n "${MI50_PREFIX_LEGACY_SOURCE_LABEL:-}" ]; then
  MI50_PREFIX_PROVENANCE_ARGS+=(--legacy-source-label "$MI50_PREFIX_LEGACY_SOURCE_LABEL")
fi
if ! PREFIX_PROVENANCE_RESULT=$(python3 "$REPO_ROOT/scripts/mi50-prefix-provenance.py" "${MI50_PREFIX_PROVENANCE_ARGS[@]}"); then
  fail 'Cached ROCm prefix provenance validation failed; refusing image assembly.'
fi
IFS='|' read -r PREFIX_INPUTS_SHA_VERIFIED_VERSION PREFIX_MI50_REPO_SHA PREFIX_INPUTS_SHA_VERIFIED PREFIX_ARMBIAN_REF \
  <<< "$PREFIX_PROVENANCE_RESULT"
[[ "$PREFIX_INPUTS_SHA_VERIFIED_VERSION" == v2 || "$PREFIX_INPUTS_SHA_VERIFIED_VERSION" == legacy-v1 ]] \
  || fail 'Prefix provenance verifier returned an invalid digest version.'
[[ "$PREFIX_ARMBIAN_REF" =~ ^[A-Za-z0-9._/-]+$ ]] || fail 'Prefix provenance verifier returned no recorded Armbian ref.'
log "Reusing ROCm prefix from MI50 source $PREFIX_MI50_REPO_SHA; ${PREFIX_INPUTS_SHA_VERIFIED_VERSION} input digest matched."
if [ "$PREFIX_ARMBIAN_REF" != "$ARMBIAN_REF" ]; then
  log "ROCm prefix manifest records the previous Armbian framework $PREFIX_ARMBIAN_REF; the cross-build reads no Armbian input, so it is reused with framework $ARMBIAN_REF."
fi

log 'Preparing the isolated Armbian Resolute profile and overlay.'
MI50_REPO="$REPO_ROOT" \
MI50_VOLUME="$BUILDER_ROOT" \
MI50_AREA="$AREA" \
MI50_ARMBIAN_BUILD="$ARMBIAN_BUILD" \
MI50_CLEAN_BUILD="$CLEAN" \
MI50_ROCM_WORK_ROOT="$WORK_ROOT" \
  bash "$REPO_ROOT/scripts/prepare-mi50-resolute-image.sh"

KERNEL_FAMILY_CONFIG="$CLEAN/$KERNEL_FAMILY_CONFIG_REL"
[ -s "$KERNEL_FAMILY_CONFIG" ] || fail "Pinned Armbian family override missing: $KERNEL_FAMILY_CONFIG"
grep -Fqx "    declare -g KERNELBRANCH=\"$KERNEL_SOURCE_REF\"" "$KERNEL_FAMILY_CONFIG" \
  || fail "Armbian family override does not pin the expected kernel source: $KERNEL_SOURCE_REF"
KERNEL_FAMILY_CONFIG_SHA=$(sha256sum "$KERNEL_FAMILY_CONFIG" | awk '{print $1}')

prepare_image_tmpfs

log "Building Orange Pi 5 Plus Resolute KDE image inside Armbian's Docker build environment."
ARMBIAN_BUILD_ARGS=(mi50-resolute PREFER_DOCKER=yes)
BUILD_STARTED=$(date +%s)
(
  cd "$CLEAN"
  ./compile.sh "${ARMBIAN_BUILD_ARGS[@]}"
)
cleanup_image_tmp_mount
trap - EXIT

IMAGE=$(find "$CLEAN/output/images" -maxdepth 1 -type f \
  -name 'Armbian-unofficial*Orangepi5-plus*resolute*current*6.18*kde-plasma*desktop.img' \
  -printf '%T@ %p\n' 2>/dev/null | sort -nr | sed -n '1p' | cut -d ' ' -f 2-)
if [ -z "$IMAGE" ] || [ ! -f "$IMAGE" ]; then
  fail 'Could not locate the generated Resolute Orange Pi 5 Plus image'
fi
IMAGE=$(realpath "$IMAGE")
IMAGE_MTIME=$(stat -c %Y "$IMAGE")
[ "$IMAGE_MTIME" -ge "$BUILD_STARTED" ] || fail "Newest image predates this build invocation: $IMAGE"

log 'Checking the Armbian build logs for the MI50 kernel patches and object compilation.'
BUILD_LOG=$(find "$CLEAN/output/logs" -maxdepth 1 -type f -name 'log-build-*.log.ans' \
  -printf '%T@ %p\n' 2>/dev/null | sort -nr | sed -n '1p' | cut -d ' ' -f 2-)
if [ -z "$BUILD_LOG" ] || [ ! -f "$BUILD_LOG" ]; then
  fail 'Armbian build log not found'
fi
BUILD_LOG_TEXT=$(plain_log "$BUILD_LOG")
grep -Fq "$KERNEL_FAMILY_CONFIG_REL" < <(grep -F 'Sourcing family configuration' "$BUILD_LOG_TEXT") \
  || fail "Armbian build log does not show the userpatches family override being sourced: $KERNEL_FAMILY_CONFIG_REL"
grep -Fq "KERNELBRANCH='$KERNEL_SOURCE_REF'" "$BUILD_LOG_TEXT" \
  || fail "Armbian build log does not prove the pinned kernel source was selected: $KERNEL_SOURCE_REF"

# Armbian reuses a kernel package it already built when its artifact version
# (which hashes the source, config and the whole patch set, user patches
# included) is unchanged; that run's log then shows no patching or compiling,
# and Armbian keeps only the latest log. So the builder retains each kernel
# build's log under the package version, and checks the kernel evidence in the
# log that built the exact package installed in this image.
KERNEL_PKG_VERSION=$(grep -o 'linux-image-current-rockchip64 = [^ ]*' "$BUILD_LOG_TEXT" | tail -n 1 | awk '{print $3}')
[[ "$KERNEL_PKG_VERSION" =~ ^6\.18\.70-[A-Za-z0-9-]+$ ]] \
  || fail "Could not identify the Linux 6.18.70 kernel package installed in the image from $BUILD_LOG"
KERNEL_EVIDENCE_DIR="$AREA/kernel-build-logs"
KERNEL_EVIDENCE="$KERNEL_EVIDENCE_DIR/kernel-$KERNEL_PKG_VERSION.log.ans"
if grep -Fq 'Building kernel' "$BUILD_LOG_TEXT"; then
  KERNEL_LOG=$BUILD_LOG
  log "This Armbian run compiled kernel package $KERNEL_PKG_VERSION."
else
  if [ ! -f "$KERNEL_EVIDENCE" ]; then
    fail "Kernel package $KERNEL_PKG_VERSION was reused from Armbian's cache and no retained build log proves its patches ($KERNEL_EVIDENCE). Remove $CLEAN/output/debs/linux-*-current-rockchip64_*__${KERNEL_PKG_VERSION}.deb and $CLEAN/output/packages-hashed/kernel-rockchip64-current_${KERNEL_PKG_VERSION}_arm64.tar so the next image build compiles and records it."
  fi
  KERNEL_LOG=$KERNEL_EVIDENCE
  log "Kernel package $KERNEL_PKG_VERSION was reused; checking the retained log that built it: $KERNEL_LOG"
fi
KERNEL_LOG_TEXT=$(plain_log "$KERNEL_LOG")
grep -Fq "$KERNEL_PKG_VERSION" "$KERNEL_LOG_TEXT" \
  || fail "Kernel build log does not name the installed kernel package $KERNEL_PKG_VERSION: $KERNEL_LOG"
grep -Fq "KERNELBRANCH='$KERNEL_SOURCE_REF'" "$KERNEL_LOG_TEXT" \
  || fail "Kernel build log does not prove the pinned kernel source was selected: $KERNEL_SOURCE_REF"
grep -Fq '0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts' "$KERNEL_LOG_TEXT" \
  || fail 'Kernel build log does not show the MI50 GTT patch'
if grep -Fq 'rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector' "$KERNEL_LOG_TEXT" \
  || grep -Fq 'rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling' "$KERNEL_LOG_TEXT"; then
  fail 'Kernel build log shows the retired rk3588-1301/1302 HDMI patches; Linux 6.18.70 must not use them'
fi
grep -Fq 'amdgpu_ttm.o' "$KERNEL_LOG_TEXT" \
  || fail 'Kernel build log does not show amdgpu_ttm.o compilation'
if [ "$KERNEL_LOG" = "$BUILD_LOG" ]; then
  mkdir -p "$KERNEL_EVIDENCE_DIR"
  cp -f -- "$BUILD_LOG" "$KERNEL_EVIDENCE"
  log "Retained this kernel build's log for later reuse: $KERNEL_EVIDENCE"
fi
grep -Fq "/armbian/.tmp ('main temporary dir')" \
  < <(grep -F 'Checked directory OK for mount options' "$BUILD_LOG_TEXT") \
  || fail 'Armbian build log does not show the .tmp mount-option check passing inside Docker'

log "Running read-only image audit: $IMAGE"
bash "$REPO_ROOT/scripts/verify-mi50-resolute-image.sh" "$IMAGE"

log 'Compressing verified image with Zstandard.'
COMPRESSED="$IMAGE.zst"
zstd -T0 -3 -f "$IMAGE" -o "$COMPRESSED"
zstd -t "$COMPRESSED"

IMAGE_SHA=$(sha256sum "$IMAGE" | awk '{print $1}')
COMPRESSED_SHA=$(sha256sum "$COMPRESSED" | awk '{print $1}')
PAYLOAD="$CLEAN/userpatches/overlay/mi50-rocm-arm64.tar.gz"
[ -s "$PAYLOAD" ] || fail "Prepared ROCm payload missing: $PAYLOAD"
PAYLOAD_SHA=$(sha256sum "$PAYLOAD" | awk '{print $1}')
PATCH="$CLEAN/userpatches/kernel/archive/rockchip64-6.18/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"
[ -s "$PATCH" ] || fail "Staged GTT kernel patch missing: $PATCH"
PATCH_SHA=$(sha256sum "$PATCH" | awk '{print $1}')
ARMBIAN_TMP_PATCH_SHA=$(sha256sum "$IMAGE_TMP_PATCH" | awk '{print $1}')
IMAGE_SHA_FILE="$IMAGE.sha256"
COMPRESSED_SHA_FILE="$COMPRESSED.sha256"
printf '%s  %s\n' "$IMAGE_SHA" "$(basename "$IMAGE")" > "$IMAGE_SHA_FILE"
printf '%s  %s\n' "$COMPRESSED_SHA" "$(basename "$COMPRESSED")" > "$COMPRESSED_SHA_FILE"

MANIFEST="$IMAGE.manifest.json"
export IMAGE COMPRESSED IMAGE_SHA COMPRESSED_SHA PAYLOAD_SHA PATCH_SHA ARMBIAN_TMP_PATCH_SHA BUILD_LOG KERNEL_LOG KERNEL_PKG_VERSION ARMBIAN_REF ROCM_VER REPO_ROOT CLEAN KERNEL_SOURCE_REF KERNEL_FAMILY_CONFIG_REL KERNEL_FAMILY_CONFIG_SHA PREFIX_MI50_REPO_SHA PREFIX_INPUTS_SHA_VERIFIED_VERSION PREFIX_INPUTS_SHA_VERIFIED PREFIX_ARMBIAN_REF MI50_DOWNSTREAM_ENABLED MI50_DOWNSTREAM_ID MI50_DOWNSTREAM_REPOSITORY MI50_DOWNSTREAM_COMMIT MI50_DOWNSTREAM_HOOK_PATH MI50_DOWNSTREAM_HOOK_SHA256 MI50_DOWNSTREAM_PAYLOAD_NAME MI50_DOWNSTREAM_PAYLOAD_SHA256
python3 - "$MANIFEST" <<'PY'
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys

manifest_path = Path(sys.argv[1])
def git_value(path: str, *args: str) -> str:
    return subprocess.check_output(["git", "-C", path, *args], text=True).strip()

image = Path(os.environ["IMAGE"])
compressed = Path(os.environ["COMPRESSED"])
source_script = Path(os.environ["REPO_ROOT"]) / "scripts/build-rocm-arm64-cross.sh"
source_text = source_script.read_text(encoding="utf-8")
source_commits = {}
for name in ["ROCM_CMAKE_COMMIT","LLVM_PROJECT_COMMIT","ROCR_RUNTIME_COMMIT","ROCMINFO_COMMIT","HIP_COMMIT","CLR_COMMIT","ROCBLAS_COMMIT","TENSILE_COMMIT","HIPBLAS_COMMON_COMMIT","HIPBLAS_COMMIT","MSGPACK_COMMIT"]:
    match = re.search(rf"(?m)^{name}=([0-9a-f]{{40}})$", source_text)
    if match is None:
        raise SystemExit(f"Missing or invalid immutable ROCm source pin: {name}")
    source_commits[name] = match.group(1)
downstream_layer = None
if os.environ.get("MI50_DOWNSTREAM_ENABLED") == "1":
    downstream_layer = {
        "id": os.environ["MI50_DOWNSTREAM_ID"],
        "repository": os.environ["MI50_DOWNSTREAM_REPOSITORY"],
        "commit": os.environ["MI50_DOWNSTREAM_COMMIT"],
        "customizer_path": os.environ["MI50_DOWNSTREAM_HOOK_PATH"],
        "customizer_sha256": os.environ["MI50_DOWNSTREAM_HOOK_SHA256"],
    }
    if os.environ.get("MI50_DOWNSTREAM_PAYLOAD_NAME"):
        downstream_layer["payload"] = {
            "name": os.environ["MI50_DOWNSTREAM_PAYLOAD_NAME"],
            "sha256": os.environ["MI50_DOWNSTREAM_PAYLOAD_SHA256"],
        }
manifest = {
    "schema": 1,
    "created_utc": datetime.now(timezone.utc).isoformat(),
    "mi50_arm_commit": git_value(os.environ["REPO_ROOT"], "rev-parse", "HEAD"),
    "rocm_prefix_source_commit": os.environ["PREFIX_MI50_REPO_SHA"],
    "rocm_prefix_inputs_digest_version": os.environ["PREFIX_INPUTS_SHA_VERIFIED_VERSION"],
    "rocm_prefix_inputs_sha256": os.environ["PREFIX_INPUTS_SHA_VERIFIED"],
    "rocm_prefix_armbian_ref": os.environ["PREFIX_ARMBIAN_REF"],
    "armbian_build_ref_requested": os.environ["ARMBIAN_REF"],
    "armbian_build_commit": git_value(os.environ["CLEAN"], "rev-parse", "HEAD"),
    "board": "orangepi5-plus",
    "distribution": "Ubuntu 26.04 Resolute",
    "desktop": "KDE Plasma mid",
    "kernel": image.name.split("_current_", 1)[1].split("_kde-plasma", 1)[0],
    "kernel_source_ref": os.environ["KERNEL_SOURCE_REF"],
    "kernel_family_config": os.environ["KERNEL_FAMILY_CONFIG_REL"],
    "kernel_family_config_sha256": os.environ["KERNEL_FAMILY_CONFIG_SHA"],
    "rocm_source_tag": os.environ["ROCM_VER"],
    "rocm_source_commits": source_commits,
    "downstream_layer": downstream_layer,
    # Alpha is awarded only after the two included source-build gates and the
    # full image-integrity audit pass. Hardware gates remain independently
    # recorded and earn no points until evidence is attached to this image SHA.
    "release_channel": "pre-release",
    "readiness": {
        "tier": "alpha",
        "score": 70,
        "max_score": 100,
        "gates": {
            "included_source_component_compile": {
                "weight": 40,
                "status": "passed",
                "components": [
                    "arm64_rocm_hip_core_prefix",
                    "arm64_rocblas",
                    "arm64_hipblas",
                    "gfx906_tensile_kernels",
                    "mi50_amdgpu_kernel_module",
                ],
            },
            "image_integrity": {
                "weight": 30,
                "status": "passed",
                "checks": [
                    "fresh_image_identity",
                    "gpt_partition_table",
                    "ext4_root_partition",
                    "resolute_release_identity",
                    "aarch64_rocm_elf",
                    "aarch64_rocblas_hipblas_elf",
                    "gfx906_tensile_kernel_present",
                    "target_rootfs_elf_dependency_closure",
                    "contained_rocm_symlinks",
                    "mi50_systemd_udev_integration",
                    "amdgpu_kernel_module_present",
                    "zstd_integrity",
                    "sha256_and_split_reassembly",
                    "docker_tmp_mount_dev_exec",
                ],
            },
            "orangepi5_plus_boot": {
                "weight": 15,
                "status": "not_tested",
                "successful_cold_boots": 0,
                "required_cold_boots": 3,
            },
            "mi50_pcie_driver_kfd": {
                "weight": 7,
                "status": "not_tested",
                "successful_cold_starts": 0,
                "required_cold_starts": 5,
            },
            "mi50_hip_workload": {
                "weight": 8,
                "status": "not_tested",
                "hip_smoke_passes": 0,
                "required_hip_smoke_passes": 10,
                "gpu_parity_passed": False,
                "inference_soak_minutes": 0,
                "required_inference_soak_minutes": 30,
            },
        },
    },
    "component_compile_validation": {
        "arm64_rocm_hip_core": "passed",
        "arm64_rocblas": "passed",
        "arm64_hipblas": "passed",
        "aarch64_fortran_link_smoke": "passed",
        "gfx906_tensile_kernels": "passed",
        "amdgpu_kernel_module": "passed",
    },
    "image_integrity_validation": "passed",
    # Build-time checks do not prove that this image boots or that a physical
    # MI50 is detected and executes workloads.
    "hardware_validation": {
        "orangepi5_plus_boot": "not_tested",
        "mi50_pcie_enumeration": "not_tested",
        "mi50_hip_execution": "not_tested",
    },
    "image_file": image.name,
    "image_bytes": image.stat().st_size,
    "image_sha256": os.environ["IMAGE_SHA"],
    "compressed_image_file": compressed.name,
    "compressed_image_bytes": compressed.stat().st_size,
    "compressed_image_sha256": os.environ["COMPRESSED_SHA"],
    "rocm_payload_sha256": os.environ["PAYLOAD_SHA"],
    "gtt_kernel_patch_sha256": os.environ["PATCH_SHA"],
    "armbian_tmp_mount_patch_sha256": os.environ["ARMBIAN_TMP_PATCH_SHA"],
    "armbian_build_log": Path(os.environ["BUILD_LOG"]).name,
    "kernel_package_version": os.environ["KERNEL_PKG_VERSION"],
    "armbian_kernel_build_log": Path(os.environ["KERNEL_LOG"]).name,
}
manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")
print(f"Wrote build manifest: {manifest_path}")
PY

REPORT_DIR="${MI50_IMAGE_REPORT_DIR:-$BUILDER_ROOT/mi50-image-report-${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}}"
REPORT_PARENT=$(dirname "$REPORT_DIR")
mkdir -p "$REPORT_PARENT"
[ ! -L "$REPORT_DIR" ] || fail "Refusing to use a symlink as the image report directory: $REPORT_DIR"
mkdir -p "$REPORT_DIR"
[ -z "$(find "$REPORT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ] \
  || fail "Image release staging directory is not empty: $REPORT_DIR"

# GitHub Releases allow assets smaller than 2 GiB each, while Actions artifact
# storage is too small for this multi-GiB disk image on common plans. Split
# the Zstandard stream into 1800 MiB parts and verify reassembly before upload.
REPORT_FREE_KB=$(df -Pk "$REPORT_DIR" | awk 'NR == 2 {print $4}')
COMPRESSED_BYTES=$(stat -c %s "$COMPRESSED")
[[ "$REPORT_FREE_KB" =~ ^[0-9]+$ ]] || fail "Could not determine free space for release staging directory: $REPORT_DIR"
REQUIRED_FREE_KB=$(((COMPRESSED_BYTES + 1023) / 1024 + 512 * 1024))
if [ "$REPORT_FREE_KB" -lt "$REQUIRED_FREE_KB" ]; then
  fail "Need $((REQUIRED_FREE_KB / 1024)) MiB free to stage the split image and report at $REPORT_DIR; found $((REPORT_FREE_KB / 1024)) MiB"
fi

COMPRESSED_BASENAME=$(basename "$COMPRESSED")
IMAGE_BASENAME=$(basename "$IMAGE")
PART_PREFIX="$REPORT_DIR/$COMPRESSED_BASENAME.part-"
split -b 1800M -d -a 3 -- "$COMPRESSED" "$PART_PREFIX"
shopt -s nullglob
PART_FILES=("$PART_PREFIX"*)
[ "${#PART_FILES[@]}" -gt 0 ] || fail "Image splitting produced no release assets"
for part in "${PART_FILES[@]}"; do
  part_bytes=$(stat -c %s "$part")
  [ "$part_bytes" -lt 2147483648 ] || fail "Release asset exceeds GitHub's 2 GiB per-file limit: $part"
done
REASSEMBLED_SHA=$(cat "${PART_FILES[@]}" | sha256sum | awk '{print $1}')
[ "$REASSEMBLED_SHA" = "$COMPRESSED_SHA" ] || fail "Split image does not reassemble to the verified Zstandard SHA-256"

cat > "$REPORT_DIR/README-download.txt" <<DOWNLOAD
MI50 Orange Pi 5 Plus Resolute image — ALPHA PRE-RELEASE
=======================================================

RELEASE CHANNEL: PRE-RELEASE
MATURITY TIER: ALPHA
READINESS SCORE: 70/100
HARDWARE VALIDATION: NOT TESTED
KERNEL SOURCE REF: $KERNEL_SOURCE_REF
ROCm PREFIX SOURCE COMMIT: $PREFIX_MI50_REPO_SHA

The included source-build gates passed (40/40 points): the ARM64 ROCm/HIP
runtime, rocBLAS, hipBLAS, gfx906 Tensile kernels and MI50 AMDGPU kernel module. All required image-integrity
checks passed (30/30 points). This qualifies the artifact as ALPHA (70/100).

BETA requires 3/3 successful cold boots of this exact image SHA-256.
RELEASE CANDIDATE requires BETA plus 5/5 MI50 PCIe/driver/KFD cold-start
checks, 10/10 HIP smoke passes, a complete GPU parity pass, and a 30-minute
inference soak on this exact image.

This image has not been boot-tested on an Orange Pi 5 Plus. MI50 PCIe
enumeration and HIP execution have not been tested on physical hardware.
Do not interpret this pre-release as hardware-validated or production-ready.

Download all image-part assets into the same directory.
Reassemble and verify the compressed image:

  cat $COMPRESSED_BASENAME.part-* > $COMPRESSED_BASENAME
  sha256sum -c $COMPRESSED_BASENAME.sha256
  zstd -t $COMPRESSED_BASENAME
  zstd -d -f $COMPRESSED_BASENAME -o $IMAGE_BASENAME
  sha256sum -c $IMAGE_BASENAME.sha256

The Zstandard image is split into 1800 MiB parts so every release asset stays
below GitHub's 2 GiB per-file limit. The full-image checksum is recorded in
the sidecar and build manifest.

This is a core MI50 platform image. It includes the ARM64 ROCm/HIP runtime,
rocBLAS, hipBLAS and gfx906 Tensile kernels. It does not include PyTorch or
bitsandbytes. First-boot MI50/PCIe/coherency validation is still required; a
successful build does not establish hardware functionality.
DOWNLOAD

cp -f "$MANIFEST" "$IMAGE_SHA_FILE" "$COMPRESSED_SHA_FILE" "$REPORT_DIR/"
cp -f "$BUILD_LOG" "$REPORT_DIR/armbian-build.log.ans"
if [ "$KERNEL_LOG" != "$BUILD_LOG" ]; then
  cp -f "$KERNEL_LOG" "$REPORT_DIR/armbian-kernel-build.log.ans"
fi

log 'Generating the image-bound SPDX SBOM and third-party notice bundle.'
bash "$REPO_ROOT/scripts/create-mi50-resolute-notice-bundle.sh" \
  "$IMAGE" "$REPORT_DIR" "$REPO_ROOT" "$WORK_ROOT" "$CLEAN"

log 'Build and audit complete.'
printf 'Raw image:        %s\n' "$IMAGE"
printf 'Raw image SHA256: %s\n' "$IMAGE_SHA"
printf 'Zstandard image:  %s\n' "$COMPRESSED"
printf 'Zstandard SHA256: %s\n' "$COMPRESSED_SHA"
printf 'Manifest:         %s\n' "$MANIFEST"
printf 'Armbian log:      %s\n' "$BUILD_LOG"
printf 'Kernel log:       %s\n' "$KERNEL_LOG"
printf 'Release assets:   %s\n' "$REPORT_DIR"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    printf '\n## MI50 Resolute image rebuild\n\n'
    printf '| Item | Result |\n|---|---|\n'
    printf '%s\n' "| Raw image | \`$IMAGE\` |"
    printf '%s\n' "| Raw SHA-256 | \`$IMAGE_SHA\` |"
    printf '%s\n' "| Zstandard image | \`$COMPRESSED\` |"
    printf '%s\n' "| Zstandard SHA-256 | \`$COMPRESSED_SHA\` |"
    printf '%s\n' "| Manifest | \`$MANIFEST\` |"
    printf '%s\n' "| Armbian commit | \`$(git -C "$CLEAN" rev-parse HEAD)\` |"
    printf '| MI50 GTT patch | applied and compiled |\n'
    printf '| Rootfs / ROCm audit | passed |\n'
    printf '\nSplit image assets and verification reports are staged for a GitHub prerelease; the raw image remains on the self-hosted builder.\n'
  } >> "$GITHUB_STEP_SUMMARY"
fi