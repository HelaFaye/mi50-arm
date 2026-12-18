#!/usr/bin/env bash
# Experimental x86_64-to-AArch64 cross-build of the ROCm 6.3.3 core HIP runtime
# and rocminfo for an Ubuntu Noble target sysroot. AMDGPU device code is emitted
# by host Clang; this is not a native ARM64 build or a hardware validation.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
ROCM_VER=${ROCM_VER:-6.3.3}
TAG="rocm-$ROCM_VER"
# Immutable commits resolved from the ROCm 6.3.3 release tag. Keep the
# release tag for human-readable provenance, but reject a moved tag.
ROCM_CMAKE_COMMIT=d70c538dd6897b7a4d6006a625cc7cb51d7cbfcd
LLVM_PROJECT_COMMIT=e5bf7e55c91490b07c49d8960fa7983d864936c4
ROCR_RUNTIME_COMMIT=637eaec61186cc1f73480d99095ac4a3b2597242
ROCMINFO_COMMIT=245f5e7d21f7a49c89a2ff304eaa80131c33dbf9
HIP_COMMIT=4f263b6e90770c55c694af6beb0924db084b952f
CLR_COMMIT=a9a80e791da96df2abca177321d11a0af5f1064a
MESA_PPA_VERSION="1.7.0+git2611101655.8731041~n~mesarc0"
WORK_ROOT=${WORK_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/mi50-arm64-cross}
CROSS_COMPILER=${CROSS_COMPILER:-clang} # clang | gcc
FORTRAN_COMPILER=${FORTRAN_COMPILER:-aarch64-linux-gnu-gfortran}
JOBS=${JOBS:-$(nproc)}
LLVM_JOBS=${LLVM_JOBS:-$(( JOBS > 4 ? 4 : JOBS ))}
LINK_JOBS=${LINK_JOBS:-1}
SYSROOT_TAR=${SYSROOT_TAR:-}
SYSROOT_SOURCE_IMG=${SYSROOT_SOURCE_IMG:-}
REQUIRE_MOUNT_POINT=${REQUIRE_MOUNT_POINT:-}
REQUIRED_MOUNT_FSTYPE=${REQUIRED_MOUNT_FSTYPE:-}
SKIP_QEMU_SMOKE=${SKIP_QEMU_SMOKE:-0}

SYSROOT="$WORK_ROOT/sysroot"
SRC="$WORK_ROOT/sources"
BLD="$WORK_ROOT/builds"
TOOLCHAIN_DIR="$WORK_ROOT/toolchain"
HOST_ROCM="$WORK_ROOT/host-rocm"
HOST_LLVM="$HOST_ROCM/llvm"
HOST_VENV="$WORK_ROOT/host-venv"
TARGET_ROCM="$WORK_ROOT/target-rocm"
TARGET_LLVM="$TARGET_ROCM/llvm"
DOWNLOADS="$WORK_ROOT/downloads"
STAGES=(preflight sysroot gl_dev_overlay toolchain host_venv fetch rocm_cmake host_llvm device_libs target_llvm comgr hipcc rocr rocminfo compiler_rt hip blas_fetch msgpack hipblas_common rocblas hipblas blas_verify verify)

log() { printf '\n[mi50-cross] %s\n' "$*"; }
die() { printf '[mi50-cross] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<USAGE
Usage: $(basename "$0") [--list | --only STAGE | START_STAGE]

Stages: ${STAGES[*]}

Environment:
  WORK_ROOT                 Workspace root (default: ~/.cache/mi50-arm64-cross)
  CROSS_COMPILER            clang (default) or gcc
  FORTRAN_COMPILER          AArch64 GNU Fortran cross-compiler (default: aarch64-linux-gnu-gfortran)
  ROCM_VER                  ROCm source tag version (default: 6.3.3)
  SYSROOT_TAR               Optional prebuilt Noble ARM64 sysroot tar archive
  SYSROOT_SOURCE_IMG        Optional read-only Noble ARM64 .img to copy and complete with -dev .debs
  REQUIRE_MOUNT_POINT       Optional exact mountpoint required for WORK_ROOT
  REQUIRED_MOUNT_FSTYPE     Optional filesystem type required (e.g. ext4)
  SKIP_QEMU_SMOKE=1          Skip QEMU execution test (ELF checks still run)
  JOBS                      Parallel build jobs (default: nproc)
USAGE
}

nearest_existing_dir() {
  local p=$1
  while [ ! -e "$p" ] && [ "$p" != / ]; do p=$(dirname "$p"); done
  printf '%s\n' "$p"
}

ensure_work_root_safe() {
  local probe info target fstype opts
  probe=$(nearest_existing_dir "$WORK_ROOT")
  [ -d "$probe" ] || die "No existing parent directory for WORK_ROOT=$WORK_ROOT"
  info=$(findmnt -T "$probe" -n -o TARGET,FSTYPE,OPTIONS) || die "findmnt failed for $probe"
  read -r target fstype opts <<<"$info"
  case ",$opts," in *,rw,*) ;; *) die "Filesystem $target ($fstype) is not mounted read-write: $opts" ;; esac
  case "$WORK_ROOT" in
    /run/media/*|/mnt/*)
      [ "$target" != / ] || die "External workspace path resolves to /; expected volume is not mounted"
      ;;
  esac
  if [ -n "$REQUIRE_MOUNT_POINT" ] && [ "$target" != "$REQUIRE_MOUNT_POINT" ]; then
    die "WORK_ROOT is on '$target', expected '$REQUIRE_MOUNT_POINT'"
  fi
  if [ -n "$REQUIRED_MOUNT_FSTYPE" ] && [ "$fstype" != "$REQUIRED_MOUNT_FSTYPE" ]; then
    die "WORK_ROOT filesystem is '$fstype', expected '$REQUIRED_MOUNT_FSTYPE'"
  fi
  mkdir -p "$SRC" "$BLD" "$TOOLCHAIN_DIR" "$HOST_ROCM" "$TARGET_ROCM" "$DOWNLOADS"
  log "Workspace verified: $WORK_ROOT (mount=$target, type=$fstype, rw)"
}

find_qemu() {
  command -v qemu-aarch64-static 2>/dev/null || command -v qemu-aarch64 2>/dev/null || return 1
}

run_chroot() {
  local root=$1
  shift
  local recovery
  recovery=$(sudo mktemp -d /mnt/mi50-arm64-chroot.XXXXXX) || die "Could not create temporary chroot mountpoint under /mnt"

  (
    # shellcheck disable=SC2317,SC2329 # Invoked indirectly by the EXIT trap below.
    cleanup_chroot() {
      local rc=$?
      trap - EXIT
      if sudo mountpoint -q "$recovery"; then
        sudo umount --recursive "$recovery" || rc=$?
      fi
      sudo rmdir "$recovery" 2>/dev/null || true
      exit "$rc"
    }
    trap cleanup_chroot EXIT

    sudo mount --bind "$root" "$recovery"
    sudo mount -o remount,bind,dev,exec "$recovery"
    # dpkg needs ldconfig and start-stop-daemon from the target sbin directories.
    sudo chroot "$recovery" /usr/bin/env \
      PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
      "$@"
  )
}

run_noble_debootstrap() {
  local root=$1
  local recovery
  recovery=$(sudo mktemp -d /mnt/mi50-arm64-debootstrap.XXXXXX) || die "Could not create temporary debootstrap mountpoint under /mnt"

  (
    # shellcheck disable=SC2317,SC2329 # Invoked indirectly by the EXIT trap below.
    cleanup_debootstrap() {
      local rc=$?
      trap - EXIT
      if sudo mountpoint -q "$recovery"; then
        sudo umount --recursive "$recovery" || rc=$?
      fi
      sudo rmdir "$recovery" 2>/dev/null || true
      exit "$rc"
    }
    trap cleanup_debootstrap EXIT

    sudo mount --bind "$root" "$recovery"
    sudo mount -o remount,bind,dev,exec "$recovery"
    sudo debootstrap --arch=arm64 --foreign --variant=minbase --components=main,universe \
      noble "$recovery" http://ports.ubuntu.com/ubuntu-ports
  )
}

install_pinned_ppa_runtime() {
  local sysroot=$1
  local deb_cache=$2
  local runtime_packages=(libgl1 libglx0 libopengl0 libglvnd0 libegl1)
  local package archive
  mkdir -p "$deb_cache"

  python3 - "$deb_cache" "$MESA_PPA_VERSION" <<'PY_MESA'
import hashlib
import os
from pathlib import Path
import urllib.request
import sys

cache = Path(sys.argv[1]).absolute()
version = sys.argv[2]
base = "https://ppa.launchpadcontent.net/ernstp/mesarc/ubuntu/"
runtime_sha256 = {
    "libgl1": "4e03d08e2c07ad3677928d44cc0a5c2c61f142d9287078186e3309fd4ce1a2de",
    "libglx0": "61bc2239f49ac722bd515dc5a78681bc15370e8d438eef0bbf93e362a3bc7d96",
    "libopengl0": "80dee6c8fc15e6ee335521f14c60129dd8b0a5b218f7518b9ec5d0a8aa5a263f",
    "libglvnd0": "ed71f15f18535aaf4c21cee61496145924230c5488237d295ee4f8a769f94516",
    "libegl1": "f4b0c14d107e9aae44330e7960a94bba29148885a5494be477904aebf492b307",
}
development_sha256 = {
    "libgl-dev": "c467a5948e4fdc5cac38d4ef08b389ab25add38e57518d1394d23178635027df",
    "libglx-dev": "3a05d92aefc99a010b476b5d0f25077c396c3dda6e2164221ea955621a9a8db4",
    "libopengl-dev": "e789a1fa89ed16f08d3f5a8f06c5285bf36e838c20902edd254c26dd992a1190",
    "libegl-dev": "446545352bf2c50d3a7a9a6ad01cec000514afc0b4fcaa555156dbf10d510d5a",
}
all_pins = {**runtime_sha256, **development_sha256}

def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

records = []
for package, expected_sha in all_pins.items():
    filename = f"pool/main/libg/libglvnd/{package}_{version}_arm64.deb"
    records.extend([
        f"Package: {package}",
        f"Version: {version}",
        "Architecture: arm64",
        f"Filename: {filename}",
        f"SHA256: {expected_sha}",
        "",
    ])

for package, expected_sha in runtime_sha256.items():
    filename = f"{package}_{version}_arm64.deb"
    archive = cache / filename
    if not archive.is_file() or sha256(archive) != expected_sha:
        temporary = archive.with_name(archive.name + f".{os.getpid()}.part")
        if temporary.exists():
            temporary.unlink()
        request = urllib.request.Request(
            base + f"pool/main/libg/libglvnd/{filename}",
            headers={"User-Agent": "mi50-arm64-cross/1"},
        )
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                with temporary.open("xb") as output:
                    while True:
                        chunk = response.read(1024 * 1024)
                        if not chunk:
                            break
                        output.write(chunk)
            actual = sha256(temporary)
            if actual != expected_sha:
                raise SystemExit(
                    f"PPA archive SHA256 mismatch for {package}: "
                    f"expected {expected_sha}, got {actual}"
                )
            os.replace(temporary, archive)
        finally:
            if temporary.exists():
                temporary.unlink()

    actual = sha256(archive)
    if actual != expected_sha:
        raise SystemExit(f"Cached PPA archive SHA256 mismatch for {package}")
    print(
        f"[mi50-cross] Verified pinned Mesa runtime {package} "
        f"{version} ({actual})"
    )

# The overlay consumes these immutable records. It does not depend on the
# mutable live PPA Packages index; every archive remains pinned by SHA-256.
index_path = cache / "PPA-Packages"
index_path.write_text("\n".join(records).rstrip() + "\n")
print(f"[mi50-cross] Wrote immutable PPA package metadata: {index_path}")
PY_MESA

  local need_install
  need_install=$(python3 - "$sysroot" "$MESA_PPA_VERSION" <<'PY_STATUS'
from pathlib import Path
import sys

root = Path(sys.argv[1])
version = sys.argv[2]
wanted = {"libgl1", "libglx0", "libopengl0", "libglvnd0", "libegl1"}
status_path = root / "var/lib/dpkg/status"
installed = {}

if status_path.is_file():
    for paragraph in status_path.read_text(errors="replace").split("\n\n"):
        fields = {}
        for line in paragraph.splitlines():
            if ": " in line and not line.startswith((" ", "\t")):
                key, value = line.split(": ", 1)
                fields[key] = value
        package = fields.get("Package")
        if package in wanted:
            installed[package] = fields

complete = all(
    installed.get(package, {}).get("Version") == version
    and installed.get(package, {}).get("Status") == "install ok installed"
    for package in wanted
)
print("0" if complete else "1")
PY_STATUS
  )

  if [ "$need_install" = 1 ]; then
    if [ ! -x "$sysroot/usr/bin/qemu-aarch64-static" ] && command -v qemu-aarch64-static >/dev/null 2>&1; then
      install -D -m 0755 "$(command -v qemu-aarch64-static)" \
        "$sysroot/usr/bin/qemu-aarch64-static"
    fi

    mkdir -p "$sysroot/var/cache/apt/archives"
    for package in "${runtime_packages[@]}"; do
      archive="$deb_cache/${package}_${MESA_PPA_VERSION}_arm64.deb"
      [ -s "$archive" ] || die "Verified PPA runtime archive is missing: $archive"
      install -m 0644 "$archive" "$sysroot/var/cache/apt/archives/"
    done

    log "Installing Ubuntu Mesa runtime dependencies and pinned GLVND PPA packages"
    run_chroot "$sysroot" env DEBIAN_FRONTEND=noninteractive apt-get update
    run_chroot "$sysroot" env DEBIAN_FRONTEND=noninteractive \
      apt-get install -y --no-install-recommends libegl-mesa0 libglx-mesa0
    run_chroot "$sysroot" dpkg -i \
      /var/cache/apt/archives/libgl1_${MESA_PPA_VERSION}_arm64.deb \
      /var/cache/apt/archives/libglx0_${MESA_PPA_VERSION}_arm64.deb \
      /var/cache/apt/archives/libopengl0_${MESA_PPA_VERSION}_arm64.deb \
      /var/cache/apt/archives/libglvnd0_${MESA_PPA_VERSION}_arm64.deb \
      /var/cache/apt/archives/libegl1_${MESA_PPA_VERSION}_arm64.deb
    run_chroot "$sysroot" apt-get clean

    sudo chown -R "$(id -u):$(id -g)" "$sysroot"
    chmod -R u+rwX "$sysroot"
  fi

  python3 - "$sysroot" "$deb_cache/PPA-Packages" <<'PY_INDEX'
import os
from pathlib import Path
import shutil
import sys

sysroot = Path(sys.argv[1])
source = Path(sys.argv[2])
target = (
    sysroot / "var/lib/apt/lists/"
    "ppa.launchpadcontent.net_ernstp_mesarc_ubuntu_dists_noble_main_binary-arm64_Packages"
)
if target.is_symlink():
    raise SystemExit(f"Refusing PPA package index symlink: {target}")
target.parent.mkdir(parents=True, exist_ok=True)
temporary = target.with_name(target.name + f".{os.getpid()}.tmp")
shutil.copyfile(source, temporary)
os.replace(temporary, target)
PY_INDEX

  python3 - "$sysroot" "$MESA_PPA_VERSION" <<'PY_VERIFY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
version = sys.argv[2]
wanted = {"libgl1", "libglx0", "libopengl0", "libglvnd0", "libegl1"}
status_path = root / "var/lib/dpkg/status"
installed = {}

for paragraph in status_path.read_text(errors="replace").split("\n\n"):
    fields = {}
    for line in paragraph.splitlines():
        if ": " in line and not line.startswith((" ", "\t")):
            key, value = line.split(": ", 1)
            fields[key] = value
    package = fields.get("Package")
    if package in wanted:
        installed[package] = fields

for package in sorted(wanted):
    record = installed.get(package, {})
    if record.get("Version") != version or record.get("Status") != "install ok installed":
        raise SystemExit(
            f"Pinned Mesa runtime package is not installed correctly: "
            f"{package}: {record}"
        )
    print(f"[mi50-cross] Runtime status verified: {package} {version}")
PY_VERIFY
}

stage_preflight() {
  [ "$(uname -m)" = x86_64 ] || die "Expected x86_64 host; found $(uname -m)"
  local cmd
  for cmd in cmake ninja git python3 pkg-config readelf findmnt tar patch sudo mount umount mountpoint; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing host tool: $cmd"
  done
  command -v clang >/dev/null 2>&1 || die "Host clang is required for AMDGPU shader assembly"
  command -v llvm-objcopy >/dev/null 2>&1 || die "Host llvm-objcopy is required for shader extraction"
  command -v llvm-strip >/dev/null 2>&1 || die "Host llvm-strip is required for cross-built Release stripping"
  grep -qi amdgpu < <(clang --print-targets 2>/dev/null) || die "Host clang has no AMDGPU backend"
  printf '.text\n' | clang -x assembler -target amdgcn-amd-amdhsa -mcpu=gfx906 -c - -o /dev/null \
    || die "Host clang cannot assemble gfx906 AMDGPU input"

  case "$CROSS_COMPILER" in
    clang)
      command -v clang++ >/dev/null 2>&1 || die "Missing clang++"
      command -v ld.lld >/dev/null 2>&1 || die "Missing ld.lld (Clang -fuse-ld=lld needs this executable)"
      printf 'int f(void) { return 0; }\n' | clang --target=aarch64-linux-gnu -x c -c - -o /dev/null \
        || die "Host clang has no working AArch64 backend"
      ;;
    gcc)
      command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || die "Missing aarch64-linux-gnu-gcc"
      command -v aarch64-linux-gnu-g++ >/dev/null 2>&1 || die "Missing aarch64-linux-gnu-g++"
      ;;
    *) die "CROSS_COMPILER must be clang or gcc" ;;
  esac

  command -v "$FORTRAN_COMPILER" >/dev/null 2>&1 || die "Missing AArch64 Fortran cross-compiler: $FORTRAN_COMPILER"
  local fortran_target
  fortran_target=$("$FORTRAN_COMPILER" -dumpmachine) || die "Could not identify target for $FORTRAN_COMPILER"
  case "$fortran_target" in
    aarch64*) ;;
    *) die "Fortran compiler targets '$fortran_target', expected AArch64" ;;
  esac

  if [ ! -f "$SYSROOT/.mi50-sysroot-complete" ]; then
    if [ -n "$SYSROOT_SOURCE_IMG" ]; then
      [ -f "$SYSROOT_SOURCE_IMG" ] || die "SYSROOT_SOURCE_IMG not found: $SYSROOT_SOURCE_IMG"
      for cmd in rsync losetup mount umount mountpoint sudo ar; do
        command -v "$cmd" >/dev/null 2>&1 || die "SYSROOT_SOURCE_IMG mode requires host tool: $cmd"
      done
    elif [ -z "$SYSROOT_TAR" ] && ! command -v mmdebstrap >/dev/null 2>&1 && ! command -v debootstrap >/dev/null 2>&1; then
      die "Provide SYSROOT_SOURCE_IMG, SYSROOT_TAR, mmdebstrap, or debootstrap"
    fi
  fi
  if [ "$SKIP_QEMU_SMOKE" != 1 ]; then
    find_qemu >/dev/null || die "Install qemu-user (qemu-aarch64 or qemu-aarch64-static), or set SKIP_QEMU_SMOKE=1"
  fi
  ensure_work_root_safe
}

verify_sysroot_contents() {
  local root=$1 rel
  for rel in \
    etc/os-release \
    usr/include/aarch64-linux-gnu/gnu/stubs.h \
    usr/include/libelf.h \
    usr/include/numa.h \
    usr/include/c++/13/vector \
    usr/lib/gcc/aarch64-linux-gnu/13/crtbeginS.o \
    usr/lib/aarch64-linux-gnu/pkgconfig/libdrm.pc \
    usr/lib/aarch64-linux-gnu/pkgconfig/libdrm_amdgpu.pc \
    lib/ld-linux-aarch64.so.1 \
    usr/lib/aarch64-linux-gnu/libc.so; do
    [ -e "$root/$rel" ] || die "Sysroot is missing $rel"
  done
  grep -q 'VERSION_CODENAME=noble' "$root/etc/os-release" || die "Sysroot is not Ubuntu Noble"
  [ -d "$root/usr/lib/gcc/aarch64-linux-gnu/13" ] || die "Noble GCC 13 runtime directory missing"
}

normalize_sysroot_symlinks() {
  python3 - "$1" <<'PY'
import os, sys
root = os.path.abspath(sys.argv[1])
count = 0
for directory, dirs, files in os.walk(root, followlinks=False):
    for name in list(dirs) + list(files):
        path = os.path.join(directory, name)
        if not os.path.islink(path):
            continue
        target = os.readlink(path)
        if target.startswith('/'):
            relative = os.path.relpath(os.path.join(root, target.lstrip('/')), directory)
            os.unlink(path)
            os.symlink(relative, path)
            count += 1
print(f"Normalized {count} absolute sysroot symlinks")
PY
}

install_noble_deb_overlays() {
  local staging=$1 deb_cache="$DOWNLOADS/noble-arm64-debs"
  mkdir -p "$deb_cache"
  python3 - "$staging" "$deb_cache" <<'PY_DEB'
import hashlib, lzma, os, subprocess, sys, urllib.request

staging = os.path.abspath(sys.argv[1])
cache = os.path.abspath(sys.argv[2])
base = "http://ports.ubuntu.com/ubuntu-ports"
suites = ("noble-updates", "noble")
wanted = [
    "libdrm-dev", "libdrm2", "libdrm-amdgpu1", "libdrm-common",
    "libpciaccess-dev", "libpciaccess0",
    "libelf-dev", "libelf1t64",
    "libnuma-dev", "libnuma1",
    "libzstd-dev", "libzstd1",
]

index = {}
for suite in suites:
    pkg_idx = os.path.join(cache, f"{suite}-main-arm64-Packages.xz")
    url = f"{base}/dists/{suite}/main/binary-arm64/Packages.xz"
    if not os.path.isfile(pkg_idx):
        print(f"[mi50-cross] Fetching package index: {url}")
        urllib.request.urlretrieve(url, pkg_idx)
    raw = lzma.decompress(open(pkg_idx, "rb").read()).decode("utf-8", "replace")
    for block in raw.split("\n\n"):
        meta = {}
        for line in block.splitlines():
            if ": " in line and not line.startswith(" "):
                k, v = line.split(": ", 1)
                meta[k] = v
        pkg = meta.get("Package")
        if pkg in wanted and pkg not in index:
            index[pkg] = meta

missing = [p for p in wanted if p not in index]
if missing:
    raise SystemExit(f"Could not find Noble ARM64 packages: {missing}")

for pkg in wanted:
    meta = index[pkg]
    rel = meta["Filename"]
    sha = meta["SHA256"]
    deb_path = os.path.join(cache, os.path.basename(rel))
    if not os.path.isfile(deb_path) or hashlib.sha256(open(deb_path, "rb").read()).hexdigest() != sha:
        deb_url = f"{base}/{rel}"
        print(f"[mi50-cross] Downloading {pkg} ({meta['Version']})")
        urllib.request.urlretrieve(deb_url, deb_path)
        got = hashlib.sha256(open(deb_path, "rb").read()).hexdigest()
        if got != sha:
            raise SystemExit(f"SHA-256 mismatch for {deb_path}: expected {sha}, got {got}")

    members = subprocess.check_output(["ar", "t", deb_path], text=True).splitlines()
    data_member = next((m for m in members if m.startswith("data.tar")), None)
    if data_member is None:
        raise SystemExit(f"No data.tar member in {deb_path}: {members}")
    comp_flag = {
        ".zst": "--zstd",
        ".xz": "--xz",
        ".gz": "--gzip",
        ".bz2": "--bzip2",
    }.get(os.path.splitext(data_member)[1], "")
    ar_proc = subprocess.Popen(["ar", "p", deb_path, data_member], stdout=subprocess.PIPE)
    tar_cmd = ["tar", "--no-same-owner", "-xf", "-", "--keep-directory-symlink"]
    if comp_flag:
        tar_cmd.append(comp_flag)
    tar_cmd.extend(["-C", staging])
    rc = subprocess.run(tar_cmd, stdin=ar_proc.stdout).returncode
    ar_rc = ar_proc.wait()
    if rc != 0 or ar_rc != 0:
        raise SystemExit(f"Failed extracting {deb_path} ({data_member}): ar={ar_rc}, tar={rc}")
print(f"Extracted {len(wanted)} Noble ARM64 runtime/dev packages cleanly")
PY_DEB
}

stage_sysroot() {
  log "Preparing Ubuntu Noble ARM64 sysroot"
  ensure_work_root_safe
  if [ -f "$SYSROOT/.mi50-sysroot-complete" ]; then
    verify_sysroot_contents "$SYSROOT"
    log "Reusing complete sysroot at $SYSROOT"
    return
  fi
  if [ -e "$SYSROOT" ] && [ -n "$(find "$SYSROOT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    die "Existing incomplete sysroot at $SYSROOT; refusing to delete or overwrite it. Inspect it and move it aside manually."
  fi

  local pkgs staging tarball
  pkgs="libc6,libc6-dev,libstdc++6,libstdc++-13-dev,libgcc-13-dev,libdrm2,libdrm-amdgpu1,libdrm-dev,libelf1t64,libelf-dev,libnuma1,libnuma-dev,zlib1g-dev,libzstd-dev,pkg-config"
  staging="$WORK_ROOT/sysroot.staging.$$"
  [ ! -e "$staging" ] || die "Staging path already exists: $staging; inspect it manually"
  mkdir -p "$staging"

  if [ -n "$SYSROOT_SOURCE_IMG" ]; then
    [ -f "$SYSROOT_SOURCE_IMG" ] || die "SYSROOT_SOURCE_IMG does not exist: $SYSROOT_SOURCE_IMG"
    log "Copying read-only ARM64 rootfs from $SYSROOT_SOURCE_IMG"
    (
      mnt=$(mktemp -d /tmp/mi50-sysroot-img.XXXXXX)
      loop=""
      # shellcheck disable=SC2317,SC2329 # Invoked indirectly by the EXIT trap below.
      cleanup_img() {
        set +e
        if [ -n "$mnt" ] && mountpoint -q "$mnt"; then sudo umount "$mnt"; fi
        if [ -n "$loop" ]; then sudo losetup -d "$loop"; fi
        if [ -n "$mnt" ] && [ -d "$mnt" ]; then rmdir "$mnt"; fi
      }
      trap cleanup_img EXIT
      loop=$(sudo losetup --find --show --read-only --partscan "$SYSROOT_SOURCE_IMG")
      sudo mount -t ext4 -o ro,noload "${loop}p1" "$mnt"
      sudo rsync -aH --numeric-ids \
        --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \
        --exclude='/run/*' --exclude='/tmp/*' --exclude='/lost+found' \
        --exclude='/home/*' --exclude='/root/*' \
        "$mnt/" "$staging/"
    )
    sudo chown -R "$(id -u):$(id -g)" "$staging"
    install_noble_deb_overlays "$staging"
  elif [ -n "$SYSROOT_TAR" ]; then
    [ -f "$SYSROOT_TAR" ] || die "SYSROOT_TAR does not exist: $SYSROOT_TAR"
    tar --no-same-owner -xf "$SYSROOT_TAR" -C "$staging"
  elif command -v mmdebstrap >/dev/null 2>&1; then
    tarball="$DOWNLOADS/noble-arm64-sysroot.$$.tar"
    mmdebstrap --mode=unshare --arch=arm64 --variant=apt \
      --components=main,universe --include="$pkgs" \
      noble "$tarball" http://ports.ubuntu.com/ubuntu-ports
    tar --no-same-owner -xf "$tarball" -C "$staging"
    rm -f "$tarball"
  else
    grep -rqE '7f454c4602010100.*b700' /proc/sys/fs/binfmt_misc/ 2>/dev/null \
      || die "debootstrap fallback requires a registered aarch64 binfmt_misc handler (or use SYSROOT_SOURCE_IMG)"
    command -v qemu-aarch64-static >/dev/null 2>&1 || die "debootstrap fallback requires qemu-aarch64-static"
    command -v sudo >/dev/null 2>&1 || die "debootstrap fallback requires sudo"
    run_noble_debootstrap "$staging"
    sudo install -m 0755 "$(command -v qemu-aarch64-static)" "$staging/usr/bin/qemu-aarch64-static"
    run_chroot "$staging" /debootstrap/debootstrap --second-stage
    run_chroot "$staging" env DEBIAN_FRONTEND=noninteractive apt-get update
    run_chroot "$staging" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      libc6-dev libstdc++-13-dev libgcc-13-dev libdrm-dev libelf-dev libnuma-dev zlib1g-dev libzstd-dev pkg-config
    sudo chown -R "$(id -u):$(id -g)" "$staging"
  fi

  chmod -R u+rwX "$staging"
  normalize_sysroot_symlinks "$staging"
  verify_sysroot_contents "$staging"
  printf 'noble-arm64-gcc13\n' > "$staging/.mi50-sysroot-complete"
  if [ -d "$SYSROOT" ]; then rmdir "$SYSROOT"; fi
  mv "$staging" "$SYSROOT"
  log "Sysroot ready: $SYSROOT"
}

stage_gl_dev_overlay() {
  log "Installing version-matched OpenGL development files into Noble sysroot"
  ensure_work_root_safe
  verify_sysroot_contents "$SYSROOT"
  install_pinned_ppa_runtime "$SYSROOT" "$DOWNLOADS/noble-arm64-debs"

  python3 - "$SYSROOT" "$DOWNLOADS/noble-arm64-debs" <<'PY_GL'
from __future__ import annotations

import hashlib
import json
import lzma
import os
import re
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tempfile
import urllib.request

import io
import tarfile

sysroot = Path(sys.argv[1]).absolute()
deb_cache = Path(sys.argv[2]).absolute()
deb_cache.mkdir(parents=True, exist_ok=True)

PPA_INDEX = sysroot / "var/lib/apt/lists/ppa.launchpadcontent.net_ernstp_mesarc_ubuntu_dists_noble_main_binary-arm64_Packages"
NOBLE_INDEX = deb_cache / "noble-main-arm64-Packages.xz"
PPA_BASE = "https://ppa.launchpadcontent.net/ernstp/mesarc/ubuntu/"
UBUNTU_BASE = "https://ports.ubuntu.com/ubuntu-ports/"
PPA_VERSION = "1.7.0+git2611101655.8731041~n~mesarc0"
X11_BASE_VERSION = "2:1.8.7-1build1"

# Package, origin, pinned version, pinned SHA256, permitted architectures.
PACKAGES = [
    ("libgl-dev", "ppa", PPA_VERSION, "c467a5948e4fdc5cac38d4ef08b389ab25add38e57518d1394d23178635027df", {"arm64"}),
    ("libglx-dev", "ppa", PPA_VERSION, "3a05d92aefc99a010b476b5d0f25077c396c3dda6e2164221ea955621a9a8db4", {"arm64"}),
    ("libopengl-dev", "ppa", PPA_VERSION, "e789a1fa89ed16f08d3f5a8f06c5285bf36e838c20902edd254c26dd992a1190", {"arm64"}),
    ("libegl-dev", "ppa", PPA_VERSION, "446545352bf2c50d3a7a9a6ad01cec000514afc0b4fcaa555156dbf10d510d5a", {"arm64"}),
    ("libx11-dev", "noble", X11_BASE_VERSION, "69b028d3917aae9fb44b2c56aa94739c7a1711afd3c86ccc7117dbf63a91c3c3", {"arm64"}),
    ("libxau-dev", "noble", "1:1.0.9-1build6", "246ffb5b49c3d26b243fe4ce18777815484112c64f167ef37cf48b805a6a4ca2", {"arm64"}),
    ("libxdmcp-dev", "noble", "1:1.1.3-0ubuntu6", "dcbc325116fd8c91188a7dc7118dbfe8948ef349f337fbcc1a57e97d42139ac5", {"arm64"}),
    ("libxcb1-dev", "noble", "1.15-1ubuntu2", "10f2f12652c1825df1158c80ce3715c2cf48eddb0d3a102191b0c5974a15bc1d", {"arm64"}),
    ("libpthread-stubs0-dev", "noble", "0.4-1build3", "c96f81b92c2ae0a40513b57df70926746165c600aaa65ae4754a0af246b52567", {"arm64"}),
    ("x11proto-dev", "noble", "2023.2-1", "3bf13a2ffb79ecd4014d438936014e5863f79eb59ebf76e8f43356271c90e7ce", {"all", "arm64"}),
    ("x11proto-core-dev", "noble", "2023.2-1", "d7c8cbeb485a45ca6e5486b46df7a5ead737440954ae4489866222101ac2f0d7", {"all", "arm64"}),
    ("xtrans-dev", "noble", "1.4.0-1", "45277c51d5d83db351b61859314b59595c9626ac372fbb2fc0d5542e169d9086", {"all", "arm64"}),
    ("xorg-sgml-doctools", "noble", "1:1.11-1.1", "277f662c6d94606c22078f2af82ac1b6e01386d5a4dec6ca7487bca4c5b23c07", {"all", "arm64"}),
]

# These runtime packages are already installed in the sysroot and must not be
# replaced by the development overlay. Their exact versions prove provenance.
RUNTIME_VERSIONS = {
    "libgl1": PPA_VERSION,
    "libglx0": PPA_VERSION,
    "libopengl0": PPA_VERSION,
    "libglvnd0": PPA_VERSION,
    "libegl1": PPA_VERSION,
    "libx11-6": X11_BASE_VERSION,
    "libxau6": "1:1.0.9-1build6",
    "libxdmcp6": "1:1.1.3-0ubuntu6",
    "libxcb1": "1.15-1ubuntu2",
}

MARKER = sysroot / ".mi50-gl-dev-overlay.json"
REQUIRED = [
    "usr/include/GL/gl.h",
    "usr/include/GL/glext.h",
    "usr/include/GL/glx.h",
    "usr/include/GL/glxext.h",
    "usr/include/EGL/egl.h",
    "usr/include/EGL/eglext.h",
    "usr/include/EGL/eglplatform.h",
    "usr/include/X11/Xlib.h",
    "usr/include/X11/Xutil.h",
    "usr/include/xcb/xcb.h",
    "usr/lib/aarch64-linux-gnu/libGL.so",
    "usr/lib/aarch64-linux-gnu/libGLX.so",
    "usr/lib/aarch64-linux-gnu/libOpenGL.so",
    "usr/lib/aarch64-linux-gnu/libEGL.so",
]


def ensure_cached_index(path: Path, url: str) -> None:
    """Fetch a missing compressed Ubuntu index without exposing partial files."""
    if path.is_symlink():
        raise SystemExit(f"Refusing package index symlink: {path}")
    if path.exists():
        if not path.is_file():
            raise SystemExit(f"Cached package index is not a regular file: {path}")
        return

    temporary = path.with_name(path.name + f".{os.getpid()}.part")
    if os.path.lexists(temporary):
        raise SystemExit(f"Package index temporary path already exists: {temporary}")

    request = urllib.request.Request(
        url,
        headers={"User-Agent": "mi50-arm64-cross/1"},
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            with temporary.open("xb") as output:
                shutil.copyfileobj(response, output)

        # Read the complete XZ stream before publishing it. This validates the
        # compressed data and checksum while preserving any pre-existing cache.
        with lzma.open(temporary, "rt", errors="replace") as stream:
            while stream.read(1024 * 1024):
                pass
        if temporary.stat().st_size == 0:
            raise SystemExit(f"Downloaded package index is empty: {url}")
        os.replace(temporary, path)
    finally:
        if temporary.exists():
            temporary.unlink()

    print(f"[mi50-cross] Cached verified Ubuntu package index: {path}")


def parse_index(path: Path, compressed: bool) -> dict[str, dict[str, str]]:
    if not path.is_file():
        raise SystemExit(f"Required cached package index is missing: {path}")
    if compressed:
        with lzma.open(path, "rt", errors="replace") as stream:
            raw = stream.read()
    else:
        raw = path.read_text(errors="replace")
    result: dict[str, dict[str, str]] = {}
    for paragraph in raw.strip().split("\n\n"):
        fields: dict[str, str] = {}
        current = None
        for line in paragraph.splitlines():
            if line.startswith((" ", "\t")) and current:
                fields[current] += " " + line.strip()
            elif ": " in line:
                key, value = line.split(": ", 1)
                fields[key] = value
                current = key
        name = fields.get("Package")
        if name:
            result[name] = fields
    return result


def parse_status(path: Path) -> dict[str, dict[str, str]]:
    if not path.is_file():
        raise SystemExit(f"Sysroot dpkg status database is missing: {path}")
    result = {}
    for paragraph in path.read_text(errors="replace").split("\n\n"):
        fields = {}
        current = None
        for line in paragraph.splitlines():
            if line.startswith((" ", "\t")) and current:
                fields[current] += " " + line.strip()
            elif ": " in line:
                key, value = line.split(": ", 1)
                fields[key] = value
                current = key
        if fields.get("Package"):
            result[fields["Package"]] = fields
    return result



ensure_cached_index(
    NOBLE_INDEX,
    UBUNTU_BASE + "dists/noble/main/binary-arm64/Packages.xz",
)

ppa_records = parse_index(PPA_INDEX, False)
noble_records = parse_index(NOBLE_INDEX, True)
status_path = sysroot / "var/lib/dpkg/status"
status = parse_status(status_path)

for package, version in RUNTIME_VERSIONS.items():
    record = status.get(package)
    if not record or record.get("Status") != "install ok installed":
        raise SystemExit(f"Expected installed runtime package is absent: {package}")
    if record.get("Version") != version:
        raise SystemExit(
            f"Runtime provenance mismatch for {package}: "
            f"expected {version}, found {record.get('Version')}"
        )

resolved = []
for package, origin, version, expected_sha, architectures in PACKAGES:
    index_by_origin = {
        "ppa": ppa_records,
        "noble": noble_records,
    }
    index = index_by_origin.get(origin)
    if index is None:
        raise SystemExit(f"Unknown pinned package origin: {origin}")
    record = index.get(package)
    if not record:
        raise SystemExit(f"{origin} package index has no record for {package}")
    if record.get("Version") != version:
        raise SystemExit(
            f"Pinned version mismatch for {package}: expected {version}, "
            f"index has {record.get('Version')}"
        )
    if record.get("Architecture") not in architectures:
        raise SystemExit(
            f"Unexpected architecture for {package}: {record.get('Architecture')}"
        )
    if record.get("SHA256") != expected_sha:
        raise SystemExit(f"Cached index SHA256 mismatch for pinned package {package}")
    rel = PurePosixPath(record.get("Filename", ""))
    if rel.is_absolute() or ".." in rel.parts or not rel.parts:
        raise SystemExit(f"Unsafe package filename for {package}: {rel}")
    resolved.append((package, origin, record, expected_sha))


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def compression_args(member: str) -> list[str]:
    if member.endswith(".zst"):
        return ["--zstd"]
    if member.endswith(".xz"):
        return ["--xz"]
    if member.endswith(".gz"):
        return ["--gzip"]
    if member.endswith(".bz2"):
        return ["--bzip2"]
    return []


def safe_member_path(name: str) -> PurePosixPath:
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts:
        raise SystemExit(f"Unsafe path in Debian data archive: {name}")
    clean = PurePosixPath(*(part for part in path.parts if part not in ("", ".")))
    return clean


preserved_documentation_conflicts: list[dict[str, object]] = []
replaced_metadata_headers: list[dict[str, object]] = []
replaced_api_headers: list[dict[str, object]] = []


def is_documentation_path(relative: Path) -> bool:
    return len(relative.parts) >= 4 and relative.parts[:3] == ("usr", "share", "doc")


def describe_entry(path: Path) -> dict[str, str]:
    if path.is_symlink():
        return {"type": "symlink", "target": os.readlink(path)}
    if path.is_file():
        return {"type": "file", "sha256": sha256(path)}
    if path.is_dir():
        return {"type": "directory"}
    return {"type": "other"}


def normalize_egl_header(data: bytes) -> bytes:
    data = re.sub(
        rb'(?m)^\*\* Khronos \$Git commit SHA1: [0-9a-f]{10} \$ on \$Git commit date: [^\r\n]+ \$\r?$',
        b'** Khronos $Git commit SHA1: <revision> $ on $Git commit date: <date> $',
        data,
    )
    return re.sub(
        rb'(?m)^/\* Generated on date [0-9]{8} \*/\r?$',
        b'/* Generated on date <date> */',
        data,
    )


def adopt_generated_egl_header(
    package: str, relative: Path, existing: Path, incoming: Path
) -> bool:
    if package != "libegl-dev" or relative.as_posix() != "usr/include/EGL/egl.h":
        return False
    if existing.is_symlink() or not existing.is_file() or not incoming.is_file():
        return False

    current_hash = sha256(existing)
    new_hash = sha256(incoming)
    existing_bytes = existing.read_bytes()
    incoming_bytes = incoming.read_bytes()

    if normalize_egl_header(existing_bytes) != normalize_egl_header(incoming_bytes):
        return False

    backup = deb_cache / "pre-overlay-preserved" / Path(*relative.parts)

    if os.path.lexists(backup):
        if backup.is_symlink() or not backup.is_file():
            raise SystemExit(f"Existing EGL header backup is not a regular file: {backup}")
        backup_hash = sha256(backup)
        if normalize_egl_header(backup.read_bytes()) != normalize_egl_header(incoming_bytes):
            raise SystemExit(f"Existing EGL header backup is not equivalent to pinned package: {backup}")

        if current_hash == new_hash:
            # A previous attempt installed the pinned header but failed before
            # writing the marker. Verify the backup and resume the audit.
            print("[mi50-cross] Recovering previously installed pinned EGL header")
        elif current_hash == backup_hash:
            # Original is still installed; proceed with the verified replacement.
            temporary = existing.with_name(existing.name + f".mi50-overlay-{os.getpid()}.tmp")
            if os.path.lexists(temporary):
                raise SystemExit(f"Refusing to overwrite existing temporary header: {temporary}")
            shutil.copy2(incoming, temporary)
            os.replace(temporary, existing)
        else:
            raise SystemExit(
                f"EGL header matches neither preserved original nor pinned version: {existing}"
            )
    else:
        if current_hash == new_hash:
            return False
        backup.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(existing, backup)
        backup_hash = sha256(backup)
        if backup_hash != current_hash:
            raise SystemExit(f"Failed to verify preserved EGL header backup: {backup}")

        temporary = existing.with_name(existing.name + f".mi50-overlay-{os.getpid()}.tmp")
        if os.path.lexists(temporary):
            raise SystemExit(f"Refusing to overwrite existing temporary header: {temporary}")
        shutil.copy2(incoming, temporary)
        os.replace(temporary, existing)

    if sha256(existing) != new_hash:
        raise SystemExit(f"Installed EGL header does not match pinned package: {existing}")

    replaced_metadata_headers.append({
        "package": package,
        "path": relative.as_posix(),
        "reason": "Only Khronos source revision/date and generated-date comments differ",
        "preserved_original": str(backup),
        "original_sha256": backup_hash,
        "installed_sha256": new_hash,
    })
    print(f"[mi50-cross] Verified pinned EGL header; original preserved at {backup}")
    return True



API_HEADER_REPLACEMENTS = {
    "usr/include/EGL/eglext.h": {
        "original_sha256": "fbc70471a706d5c36427f032fa528de72bb0cfa2efb278d82b6bf2f675543295",
        "installed_sha256": "a5f574a0074001400c6c50232235ee00e9a67b2168bfd1c364ba0f6f52e5a75c",
        "reason": (
            "Adopts the pinned Khronos EGL extension header matching the pinned "
            "libegl1 runtime; includes 2026 extension definitions and the revised "
            "EGL_EXT_surface_compression query signature."
        ),
    },
    "usr/include/EGL/eglplatform.h": {
        "original_sha256": "1081d0dd1099f5f0367d21c2949e3be344d3fe37c41e7cab907b12ef71f95703",
        "installed_sha256": "25b5391655effcf363a38fa00c3154f356a3eab3d35dc067847875513cf1e441",
        "reason": (
            "Adopts the pinned Khronos EGL platform header, which adds QNX "
            "native-type definitions while preserving the Linux platform branch."
        ),
    },
}

replaced_api_headers: list[dict[str, object]] = []


def adopt_pinned_egl_api_header(
    package: str, relative: Path, existing: Path, incoming: Path
) -> bool:
    if package != "libegl-dev":
        return False

    expected = API_HEADER_REPLACEMENTS.get(relative.as_posix())
    if expected is None:
        return False

    if (
        existing.is_symlink()
        or not existing.is_file()
        or incoming.is_symlink()
        or not incoming.is_file()
    ):
        raise SystemExit(
            f"Refusing non-regular EGL API header replacement: {relative}"
        )

    expected_old_hash = str(expected["original_sha256"])
    expected_new_hash = str(expected["installed_sha256"])
    incoming_hash = sha256(incoming)

    if incoming_hash != expected_new_hash:
        raise SystemExit(
            f"Pinned EGL API header has unexpected bytes: {relative}; "
            f"expected {expected_new_hash}, got {incoming_hash}"
        )

    current_hash = sha256(existing)
    backup = deb_cache / "pre-overlay-preserved" / Path(*relative.parts)

    if os.path.lexists(backup):
        if backup.is_symlink() or not backup.is_file():
            raise SystemExit(
                f"Existing EGL API header backup is not a regular file: {backup}"
            )

        backup_hash = sha256(backup)
        if backup_hash != expected_old_hash:
            raise SystemExit(
                f"Existing EGL API header backup has unexpected bytes: {backup}; "
                f"expected {expected_old_hash}, got {backup_hash}"
            )
    else:
        if current_hash == expected_new_hash:
            # No original to preserve: an earlier overlay added the pinned
            # header to a sysroot that had none (a fresh minbase sysroot ships
            # no EGL headers) and recorded no replacement. A replacement always
            # writes its backup first, so a missing backup means nothing was
            # replaced. Let the identical-file shortcut keep it.
            return False
        if current_hash != expected_old_hash:
            raise SystemExit(
                f"Cannot establish original EGL API header for {relative}; "
                f"expected {expected_old_hash}, got {current_hash}, "
                "and no verified backup exists"
            )

        backup.parent.mkdir(parents=True, exist_ok=True)
        if os.path.lexists(backup):
            raise SystemExit(
                f"Refusing to overwrite EGL API header backup: {backup}"
            )

        shutil.copy2(existing, backup)
        backup_hash = sha256(backup)

        if backup_hash != expected_old_hash:
            raise SystemExit(
                f"Preserved EGL API header backup failed verification: {backup}"
            )

    if current_hash == expected_old_hash:
        temporary = existing.with_name(
            existing.name + f".mi50-overlay-{os.getpid()}.tmp"
        )
        if os.path.lexists(temporary):
            raise SystemExit(
                f"Refusing to overwrite temporary EGL API header: {temporary}"
            )

        shutil.copy2(incoming, temporary)
        if sha256(temporary) != expected_new_hash:
            raise SystemExit(
                f"Temporary EGL API header failed verification: {temporary}"
            )
        os.replace(temporary, existing)

    elif current_hash == expected_new_hash:
        print(
            "[mi50-cross] Recovering previously installed pinned EGL API header: "
            f"{relative}"
        )

    else:
        raise SystemExit(
            f"Refusing unexpected existing EGL API header: {relative}; "
            f"got {current_hash}"
        )

    installed_hash = sha256(existing)
    if installed_hash != expected_new_hash:
        raise SystemExit(
            f"Installed EGL API header failed verification: {existing}"
        )

    replaced_api_headers.append({
        "package": package,
        "package_archive_sha256": (
            "446545352bf2c50d3a7a9a6ad01cec000514afc0b4fcaa555156dbf10d510d5a"
        ),
        "path": relative.as_posix(),
        "reason": expected["reason"],
        "preserved_original": str(backup),
        "original_sha256": backup_hash,
        "installed_sha256": installed_hash,
    })

    print(
        "[mi50-cross] Adopted verified pinned EGL API header; "
        f"original preserved at {backup}"
    )
    return True


def preserve_documentation_conflict(
    package: str, relative: Path, existing: Path, incoming: Path
) -> bool:
    if not is_documentation_path(relative):
        return False

    record = {
        "package": package,
        "path": relative.as_posix(),
        "existing": describe_entry(existing),
        "incoming": describe_entry(incoming),
    }
    preserved_documentation_conflicts.append(record)
    print(
        "[mi50-cross] Preserving existing documentation collision: "
        f"{package}: {relative.as_posix()}"
    )
    return True


def merge_tree(source: Path, package: str) -> None:
    entries = sorted(
        source.rglob("*"),
        key=lambda p: (len(p.relative_to(source).parts), str(p))
    )
    skipped_doc_prefixes: set[Path] = set()

    for src in entries:
        relative = src.relative_to(source)

        # If an existing documentation path blocks a package directory,
        # preserve that path and skip its incoming descendants as well.
        if any(
            relative == prefix or prefix in relative.parents
            for prefix in skipped_doc_prefixes
        ):
            continue

        dst = sysroot.joinpath(*relative.parts)
        parent = dst.parent
        parent.mkdir(parents=True, exist_ok=True)
        parent_real = parent.resolve()
        if not parent_real.is_relative_to(sysroot.resolve()):
            raise SystemExit(
                f"Overlay destination escapes sysroot through a parent symlink: {dst}"
            )

        if src.is_symlink():
            link = os.readlink(src)
            if os.path.isabs(link):
                raise SystemExit(
                    f"Refusing absolute symlink from overlay: {relative} -> {link}"
                )
            normalized = os.path.normpath(os.path.join(str(relative.parent), link))
            if normalized == ".." or normalized.startswith("../"):
                raise SystemExit(
                    f"Refusing escaping symlink from overlay: {relative} -> {link}"
                )
            if dst.is_symlink() and os.readlink(dst) == link:
                continue
            if os.path.lexists(dst):
                if preserve_documentation_conflict(package, relative, dst, src):
                    continue
                raise SystemExit(
                    f"Overlay would replace an existing non-identical path: {dst}"
                )
            dst.symlink_to(link)

        elif src.is_dir():
            if os.path.lexists(dst) and not dst.is_dir():
                if preserve_documentation_conflict(package, relative, dst, src):
                    skipped_doc_prefixes.add(relative)
                    continue
                raise SystemExit(
                    f"Overlay directory conflicts with existing path: {dst}"
                )
            dst.mkdir(parents=True, exist_ok=True)

        elif src.is_file():
            if os.path.lexists(dst):
                # Run the pinned API-header adopter before the identical-file
                # shortcut. This lets an interrupted overlay reconstruct its
                # replacement audit records from verified original backups.
                # Both EGL header adopters must run before the identical-file
                # shortcut so interrupted installations reconstruct marker records.
                if adopt_pinned_egl_api_header(package, relative, dst, src):
                    continue
                if adopt_generated_egl_header(package, relative, dst, src):
                    continue
                if (
                    dst.is_file()
                    and not dst.is_symlink()
                    and sha256(dst) == sha256(src)
                ):
                    continue
                if preserve_documentation_conflict(package, relative, dst, src):
                    continue
                raise SystemExit(
                    f"Overlay would replace an existing non-identical path: {dst}"
                )
            shutil.copy2(src, dst, follow_symlinks=False)

        else:
            raise SystemExit(
                f"Unsupported special file in package overlay: {src}"
            )


for package, origin, record, expected_sha in resolved:
    basename = Path(record["Filename"]).name
    deb = deb_cache / basename
    if not deb.is_file() or sha256(deb) != expected_sha:
        base_by_origin = {
            "ppa": PPA_BASE,
            "noble": UBUNTU_BASE,
        }
        base = base_by_origin.get(origin)
        if base is None:
            raise SystemExit(f"Unknown download origin: {origin}")
        url = base + record["Filename"]
        temporary = deb.with_suffix(deb.suffix + ".part")
        print(f"[mi50-cross] Downloading pinned {origin} package {package} {record['Version']}")
        try:
            request = urllib.request.Request(url, headers={"User-Agent": "mi50-arm64-cross/1"})
            with urllib.request.urlopen(request, timeout=60) as response, temporary.open("wb") as output:
                shutil.copyfileobj(response, output)
            actual = sha256(temporary)
            if actual != expected_sha:
                raise SystemExit(
                    f"SHA256 mismatch for {package}: expected {expected_sha}, got {actual}"
                )
            os.replace(temporary, deb)
        finally:
            if temporary.exists():
                temporary.unlink()
    if sha256(deb) != expected_sha:
        raise SystemExit(f"Cached archive SHA256 mismatch for {package}")

    members = subprocess.check_output(["ar", "t", str(deb)], text=True).splitlines()
    data_member = next((member for member in members if member.startswith("data.tar")), None)
    if not data_member:
        raise SystemExit(f"No data.tar member found in {deb}")
    payload = subprocess.check_output(["ar", "p", str(deb), data_member])
    comp = compression_args(data_member)
    listing = subprocess.run(["tar", *comp, "-tf", "-"], input=payload,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if listing.returncode:
        raise SystemExit(f"Cannot list data archive for {package}: {listing.stderr.decode(errors='replace')}")
    for name in listing.stdout.splitlines():
        safe_member_path(os.fsdecode(name))
    with tempfile.TemporaryDirectory(prefix=f"mi50-gl-{package}-", dir=deb_cache) as temporary_dir:
        package_root = Path(temporary_dir)
        extract = subprocess.run(
            ["tar", "--no-same-owner", *comp, "-xf", "-", "--keep-directory-symlink", "-C", str(package_root)],
            input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        if extract.returncode:
            raise SystemExit(
                f"Cannot extract {package}: {extract.stderr.decode(errors='replace')}"
            )
        merge_tree(package_root, package)
    print(f"[mi50-cross] Added verified development payload: {package}")

for relative in REQUIRED:
    path = sysroot / relative
    if not os.path.lexists(path):
        raise SystemExit(f"Required OpenGL development artifact was not installed: {path}")

marker_data = {
    "schema": 1,
    "overlay": "mi50-gl-dev",
    "runtime_provenance": "ernstp/mesarc noble + Ubuntu Noble base X11",
    "packages": [
        {"name": name, "origin": origin, "version": record["Version"], "sha256": digest}
        for name, origin, record, digest in resolved
    ],
    "required_paths": REQUIRED,
    "preserved_documentation_conflicts": preserved_documentation_conflicts,
    "replaced_metadata_headers": replaced_metadata_headers,
    "replaced_api_headers": replaced_api_headers,
}
temporary_marker = MARKER.with_suffix(".tmp")
temporary_marker.write_text(json.dumps(marker_data, indent=2) + "\n")
os.replace(temporary_marker, MARKER)
print(f"[mi50-cross] OpenGL development overlay verified: {MARKER}")
PY_GL

  for artifact in \
    "$SYSROOT/usr/include/GL/gl.h" \
    "$SYSROOT/usr/include/GL/glext.h" \
    "$SYSROOT/usr/include/GL/glx.h" \
    "$SYSROOT/usr/include/GL/glxext.h" \
    "$SYSROOT/usr/include/EGL/egl.h" \
    "$SYSROOT/usr/include/EGL/eglext.h" \
    "$SYSROOT/usr/include/EGL/eglplatform.h" \
    "$SYSROOT/usr/include/X11/Xlib.h" \
    "$SYSROOT/usr/include/X11/Xutil.h" \
    "$SYSROOT/usr/include/xcb/xcb.h" \
    "$SYSROOT/usr/lib/aarch64-linux-gnu/libGL.so" \
    "$SYSROOT/usr/lib/aarch64-linux-gnu/libGLX.so" \
    "$SYSROOT/usr/lib/aarch64-linux-gnu/libOpenGL.so" \
    "$SYSROOT/usr/lib/aarch64-linux-gnu/libEGL.so"; do
    [ -e "$artifact" ] || die "OpenGL development overlay is incomplete: $artifact"
  done
  log "OpenGL development overlay is ready"
}

stage_toolchain() {
  log "Creating isolated cross toolchain and host LLVM package shims"
  ensure_work_root_safe
  verify_sysroot_contents "$SYSROOT"
  local shim_dir tc_file host_clang host_clangxx host_objcopy host_strip gcc_dir llvm_ver
  shim_dir="$TOOLCHAIN_DIR/host-llvm-cmake"
  mkdir -p "$shim_dir"
  host_clang=$(command -v clang)
  host_clangxx=$(command -v clang++)
  host_objcopy=$(command -v llvm-objcopy)
  host_strip=$(command -v llvm-strip)
  llvm_ver=23.1.5
  if command -v llvm-config >/dev/null 2>&1; then llvm_ver=$(llvm-config --version); fi

  cat > "$shim_dir/LLVMConfig.cmake" <<EOF_CMAKE
# Minimal host-tool shim. ROCR Runtime only needs imported clang and llvm-objcopy executables.
set(LLVM_FOUND TRUE)
set(LLVM_VERSION "$llvm_ver")
set(LLVM_PACKAGE_VERSION "$llvm_ver")
if(NOT TARGET llvm-objcopy)
  add_executable(llvm-objcopy IMPORTED GLOBAL)
  set_target_properties(llvm-objcopy PROPERTIES IMPORTED_LOCATION "$host_objcopy")
endif()
EOF_CMAKE
  local asm_clang="$host_clang"
  if ! printf '.text\n' | "$host_clang" -x assembler -target amdgcn-amd-amdhsa -mcpu=gfx940 -c - -o /dev/null >/dev/null 2>&1; then
    asm_clang="$shim_dir/amdgpu-asm-clang"
    cat > "$asm_clang" <<EOF_WRAP
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case "\$a" in
    -mcpu=gfx940|-mcpu=gfx941) args+=("-mcpu=gfx942") ;;
    *) args+=("\$a") ;;
  esac
done
exec "$host_clang" "\${args[@]}"
EOF_WRAP
    chmod +x "$asm_clang"
  fi
  cat > "$shim_dir/ClangConfig.cmake" <<EOF_CMAKE
# Minimal host-tool shim. No Arch LLVM library or include paths are imported.
set(Clang_FOUND TRUE)
set(CLANG_FOUND TRUE)
if(NOT TARGET clang)
  add_executable(clang IMPORTED GLOBAL)
  set_target_properties(clang PROPERTIES IMPORTED_LOCATION "$asm_clang")
endif()
EOF_CMAKE

  gcc_dir="$SYSROOT/usr/lib/gcc/aarch64-linux-gnu/13"
  [ -d "$gcc_dir" ] || die "Missing Noble GCC 13 installation: $gcc_dir"
  tc_file="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake"
  cat > "$tc_file" <<EOF_CMAKE
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_SYSROOT "$SYSROOT")
set(CMAKE_FIND_ROOT_PATH "$SYSROOT" "$TARGET_ROCM" "$TOOLCHAIN_DIR")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

set(ENV{PKG_CONFIG_PATH} "")
set(ENV{PKG_CONFIG_DIR} "")
set(ENV{PKG_CONFIG_LIBDIR} "$SYSROOT/usr/lib/aarch64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig:$SYSROOT/usr/lib/pkgconfig")
set(ENV{PKG_CONFIG_SYSROOT_DIR} "$SYSROOT")
set(PKG_CONFIG_EXECUTABLE "/usr/bin/pkg-config" CACHE FILEPATH "Host pkg-config with Noble-only search paths" FORCE)

set(CMAKE_STRIP "$host_strip" CACHE FILEPATH "AArch64-capable llvm-strip" FORCE)
if(NOT DEFINED LLVM_DIR)
  set(LLVM_DIR "$shim_dir" CACHE PATH "Host LLVM executable shim")
endif()
if(NOT DEFINED Clang_DIR)
  set(Clang_DIR "$shim_dir" CACHE PATH "Host Clang executable shim")
endif()
EOF_CMAKE

  if [ "$CROSS_COMPILER" = clang ]; then
    cat >> "$tc_file" <<EOF_CMAKE

set(CMAKE_C_COMPILER "$host_clang")
set(CMAKE_CXX_COMPILER "$host_clangxx")
set(CMAKE_C_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_CXX_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_ASM_COMPILER "$host_clang")
set(CMAKE_ASM_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_ASM_FLAGS_INIT "--gcc-install-dir=$gcc_dir")
set(CMAKE_C_FLAGS_INIT "--gcc-install-dir=$gcc_dir")
set(CMAKE_CXX_FLAGS_INIT "--gcc-install-dir=$gcc_dir -stdlib=libstdc++")
set(CMAKE_EXE_LINKER_FLAGS_INIT "--gcc-install-dir=$gcc_dir -fuse-ld=lld -Wl,-rpath-link,$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "--gcc-install-dir=$gcc_dir -fuse-ld=lld -Wl,-rpath-link,$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "--gcc-install-dir=$gcc_dir -fuse-ld=lld -Wl,-rpath-link,$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib")
EOF_CMAKE
  else
    local host_gcc host_gxx
    host_gcc=$(command -v aarch64-linux-gnu-gcc)
    host_gxx=$(command -v aarch64-linux-gnu-g++)
    cat >> "$tc_file" <<EOF_CMAKE

set(CMAKE_C_COMPILER "$host_gcc")
set(CMAKE_CXX_COMPILER "$host_gxx")
set(CMAKE_C_FLAGS_INIT "-B$gcc_dir")
set(CMAKE_CXX_FLAGS_INIT "-nostdinc++ -isystem $SYSROOT/usr/include/c++/13 -isystem $SYSROOT/usr/include/aarch64-linux-gnu/c++/13 -isystem $SYSROOT/usr/include/c++/13/backward -B$gcc_dir")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-B$gcc_dir -L$gcc_dir -Wl,-rpath-link,$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-B$gcc_dir -L$gcc_dir -Wl,-rpath-link,$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "-B$gcc_dir -L$gcc_dir -Wl,-rpath-link,$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib")
EOF_CMAKE
  fi

  # A small C++ ABI canary is linked and checked before building ROCm sources.
  local canary_dir
  canary_dir="$BLD/abi-canary"
  mkdir -p "$canary_dir"
  cat > "$canary_dir/canary.cpp" <<'EOF_CPP'
#include <iostream>
#include <string>
int main() { std::string s = "Noble ABI"; std::cout << s << '\n'; }
EOF_CPP
  if [ "$CROSS_COMPILER" = clang ]; then
    clang++ --target=aarch64-linux-gnu --sysroot="$SYSROOT" --gcc-install-dir="$gcc_dir" \
      -stdlib=libstdc++ -fuse-ld=lld -std=c++17 "$canary_dir/canary.cpp" -o "$canary_dir/canary"
  else
    aarch64-linux-gnu-g++ --sysroot="$SYSROOT" -nostdinc++ \
      -isystem "$SYSROOT/usr/include/c++/13" \
      -isystem "$SYSROOT/usr/include/aarch64-linux-gnu/c++/13" \
      -isystem "$SYSROOT/usr/include/c++/13/backward" \
      -B"$gcc_dir" -L"$gcc_dir" -std=c++17 "$canary_dir/canary.cpp" -o "$canary_dir/canary"
  fi
  log "Toolchain generated: $tc_file"
  check_elf_tree "$canary_dir/canary"
}

clone_rocm_repo() {
  local repo=$1 dir="$SRC/$2" expected_commit=${3:-} actual
  if [ -e "$dir" ] && [ ! -d "$dir/.git" ]; then die "Source path exists but is not a Git checkout: $dir"; fi
  if [ ! -d "$dir/.git" ]; then
    git clone --depth 1 --branch "$TAG" "https://github.com/ROCm/$repo.git" "$dir"
  fi
  if [ -n "$expected_commit" ]; then
    actual=$(git -C "$dir" rev-parse HEAD) || die "Cannot resolve $repo source commit"
    [ "$actual" = "$expected_commit" ] || die "$dir is at commit $actual, expected pinned commit $expected_commit"
  else
    actual=$(git -C "$dir" describe --tags --exact-match 2>/dev/null || true)
    [ "$actual" = "$TAG" ] || die "$dir is at tag '$actual', expected '$TAG'; refusing to build an unpinned source tree"
  fi
}

apply_patch_idempotent() {
  local dir=$1 patch_file=$2
  if git -C "$dir" apply --reverse --check "$patch_file" >/dev/null 2>&1; then
    log "Patch already applied: $(basename "$patch_file")"
  else
    git -C "$dir" apply --check "$patch_file" || die "Patch dry-run failed: $patch_file"
    git -C "$dir" apply "$patch_file"
    log "Applied patch: $(basename "$patch_file")"
  fi
}


apply_clr_hip_graph_api_patch() {
  local dir=$1
  local legacy_patch="$REPO_ROOT/patches/0010-clr-hip-version-script-combined.patch"
  local patch_file="$REPO_ROOT/patches/0011-clr-hip-graph-api-forwarders.patch"

  if git -C "$dir" apply --reverse --check "$patch_file" >/dev/null 2>&1; then
    log "Replacement patch already applied: $(basename "$patch_file")"
    return
  fi

  if [ -f "$legacy_patch" ] &&
     git -C "$dir" apply --reverse --check "$legacy_patch" >/dev/null 2>&1; then
    git -C "$dir" apply --reverse "$legacy_patch" ||
      die "Failed to reverse legacy patch: $legacy_patch"
    log "Reversed legacy patch: $(basename "$legacy_patch")"
  fi

  apply_patch_idempotent "$dir" "$patch_file"
}

stage_host_venv() {
  log "Preparing host Python build-helper venv"
  ensure_work_root_safe
  if [ ! -x "$HOST_VENV/bin/python" ]; then
    python3 -m venv "$HOST_VENV"
  fi
  "$HOST_VENV/bin/python" -c 'import yaml, msgpack, joblib, CppHeaderParser' >/dev/null 2>&1 || \
    "$HOST_VENV/bin/pip" install -q --upgrade pip pyyaml msgpack joblib CppHeaderParser
}

stage_fetch() {
  log "Fetching pinned ROCm $TAG source trees"
  ensure_work_root_safe
  clone_rocm_repo rocm-cmake rocm-cmake "$ROCM_CMAKE_COMMIT"
  clone_rocm_repo llvm-project llvm-project "$LLVM_PROJECT_COMMIT"
  clone_rocm_repo ROCR-Runtime ROCR-Runtime "$ROCR_RUNTIME_COMMIT"
  clone_rocm_repo rocminfo rocminfo "$ROCMINFO_COMMIT"
  clone_rocm_repo HIP HIP "$HIP_COMMIT"
  clone_rocm_repo clr clr "$CLR_COMMIT"
  apply_patch_idempotent "$SRC/rocminfo" "$REPO_ROOT/patches/0001-rocminfo-cross-system-processor.patch"
  apply_patch_idempotent "$SRC/ROCR-Runtime" "$REPO_ROOT/patches/0002-rocr-runtime-aarch64-intrinsics.patch"
  apply_patch_idempotent "$SRC/llvm-project" "$REPO_ROOT/patches/0003-device-libs-cmake4-cmp0053.patch"
  apply_patch_idempotent "$SRC/llvm-project" "$REPO_ROOT/patches/0004-comgr-cross-host-tools.patch"
  apply_patch_idempotent "$SRC/clr" "$REPO_ROOT/patches/0005-clr-cross-host-tools-and-hip-config.patch"
  apply_patch_idempotent "$SRC/HIP" "$REPO_ROOT/patches/0006-hip-lang-config-cross-target.patch"
  apply_patch_idempotent "$SRC/clr" "$REPO_ROOT/patches/0007-clr-aarch64-memory-barriers.patch"
  apply_clr_hip_graph_api_patch "$SRC/clr"
}

stage_rocm_cmake() {
  log "Installing rocm-cmake ($TAG) to host and target prefixes"
  [ -d "$SRC/rocm-cmake/.git" ] || die "Run fetch stage first"
  local prefix
  for prefix in "$HOST_ROCM" "$TARGET_ROCM"; do
    cmake -S "$SRC/rocm-cmake" -B "$BLD/rocm-cmake" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX="$prefix"
    cmake --build "$BLD/rocm-cmake" --parallel "$JOBS"
    cmake --install "$BLD/rocm-cmake"
  done
}

stage_host_llvm() {
  log "Building host ROCm LLVM/Clang/LLD (X86;AArch64;AMDGPU, LLVM_JOBS=$LLVM_JOBS, LINK_JOBS=$LINK_JOBS)"
  [ -d "$SRC/llvm-project/.git" ] || die "Run fetch stage first"
  local host_clang host_clangxx t
  host_clang=$(command -v clang)
  host_clangxx=$(command -v clang++)
  cmake -S "$SRC/llvm-project/llvm" -B "$BLD/host-llvm" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$host_clang" \
    -DCMAKE_CXX_COMPILER="$host_clangxx" \
    -DCMAKE_CXX_FLAGS="-include cstdint" \
    -DCMAKE_INSTALL_PREFIX="$HOST_LLVM" \
    -DLLVM_TARGETS_TO_BUILD="X86;AArch64;AMDGPU" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_BUILD_DOCS=OFF \
    -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF \
    -DLLVM_ENABLE_ZLIB=ON \
    -DLLVM_ENABLE_ZSTD=ON \
    -DLLVM_USE_LINKER=lld \
    -DLLVM_PARALLEL_LINK_JOBS="$LINK_JOBS"
  cmake --build "$BLD/host-llvm" --parallel "$LLVM_JOBS"
  cmake --install "$BLD/host-llvm"
  mkdir -p "$HOST_ROCM/bin" "$HOST_ROCM/lib"
  ln -sfn ../llvm "$HOST_ROCM/lib/llvm"
  for t in clang clang++; do
    ln -sf "$t" "$HOST_LLVM/bin/amd$t"
    ln -sf "$HOST_LLVM/bin/$t" "$HOST_ROCM/bin/amd$t"
  done
}

stage_device_libs() {
  log "Building ROCm Device Libs (AMDGCN bitcode)"
  [ -d "$SRC/llvm-project/.git" ] || die "Run fetch stage first"
  [ -x "$HOST_LLVM/bin/clang" ] || die "Run host_llvm stage first"
  [ -f "$HOST_ROCM/share/rocm/cmake/ROCMConfig.cmake" ] || die "Run rocm_cmake stage first"
  apply_patch_idempotent "$SRC/llvm-project" "$REPO_ROOT/patches/0003-device-libs-cmake4-cmp0053.patch"
  local host_clang host_clangxx
  host_clang=$(command -v clang)
  host_clangxx=$(command -v clang++)
  cmake -S "$SRC/llvm-project/amd/device-libs" -B "$BLD/device-libs" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$host_clang" \
    -DCMAKE_CXX_COMPILER="$host_clangxx" \
    -DCMAKE_CXX_FLAGS="-include cstdint" \
    -DCMAKE_PREFIX_PATH="$HOST_LLVM;$HOST_ROCM" \
    -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM"
  cmake --build "$BLD/device-libs" --parallel "$JOBS"
  cmake --install "$BLD/device-libs"
}

stage_target_llvm() {
  log "Cross-building target ARM64 ROCm LLVM/Clang/LLD (AArch64;AMDGPU, LLVM_JOBS=$LLVM_JOBS, LINK_JOBS=$LINK_JOBS)"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/llvm-project/.git" ] || die "Run fetch stage first"
  [ -x "$HOST_LLVM/bin/llvm-tblgen" ] || die "Run host_llvm stage first"
  [ -x "$HOST_LLVM/bin/clang-tblgen" ] || die "Run host_llvm stage first"
  local t
  cmake -S "$SRC/llvm-project/llvm" -B "$BLD/target-llvm" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" \
    -DCMAKE_INSTALL_PREFIX="$TARGET_LLVM" \
    -DCMAKE_INSTALL_RPATH="\$ORIGIN/../lib" \
    -DLLVM_HOST_TRIPLE=aarch64-unknown-linux-gnu \
    -DLLVM_DEFAULT_TARGET_TRIPLE=aarch64-unknown-linux-gnu \
    -DLLVM_TARGETS_TO_BUILD="AArch64;AMDGPU" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_NATIVE_TOOL_DIR="$HOST_LLVM/bin" \
    -DLLVM_TABLEGEN="$HOST_LLVM/bin/llvm-tblgen" \
    -DCLANG_TABLEGEN="$HOST_LLVM/bin/clang-tblgen" \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_BUILD_DOCS=OFF \
    -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF \
    -DLLVM_ENABLE_ZLIB=ON \
    -DLLVM_ENABLE_ZSTD=ON \
    -DLLVM_PARALLEL_LINK_JOBS="$LINK_JOBS"
  cmake --build "$BLD/target-llvm" --parallel "$LLVM_JOBS"
  cmake --install "$BLD/target-llvm"
  mkdir -p "$TARGET_ROCM/bin" "$TARGET_ROCM/lib"
  ln -sfn ../llvm "$TARGET_ROCM/lib/llvm"
  for t in clang clang++; do
    ln -sf "$t" "$TARGET_LLVM/bin/amd$t"
    ln -sf "$TARGET_LLVM/bin/$t" "$TARGET_ROCM/bin/amd$t"
  done
}

stage_comgr() {
  log "Cross-building amd_comgr"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/llvm-project/.git" ] || die "Run fetch stage first"
  [ -x "$HOST_LLVM/bin/clang" ] || die "Run host_llvm stage first"
  [ -f "$TARGET_ROCM/lib/cmake/AMDDeviceLibs/AMDDeviceLibsConfig.cmake" ] || die "Run device_libs stage first"
  [ -f "$TARGET_LLVM/lib/cmake/llvm/LLVMConfig.cmake" ] || die "Run target_llvm stage first"
  [ -f "$TARGET_LLVM/lib/cmake/clang/ClangConfig.cmake" ] || die "Run target_llvm stage first"
  [ -f "$TARGET_LLVM/lib/cmake/lld/LLDConfig.cmake" ] || die "Run target_llvm stage first"
  apply_patch_idempotent "$SRC/llvm-project" "$REPO_ROOT/patches/0004-comgr-cross-host-tools.patch"

  local host_cc
  host_cc=$(command -v clang || command -v gcc)
  mkdir -p "$BLD/comgr-host"
  cat > "$BLD/comgr-host/bc2h.c" <<'BC2H_EOF'
#include <stdio.h>
int main(int argc, char **argv){
    FILE *ifp, *ofp;
    int c, i, l;
    if (argc != 4) return 1;
    ifp = fopen(argv[1], "rb");
    if (!ifp) return 1;
    i = fseek(ifp, 0, SEEK_END);
    if (i < 0) return 1;
    l = ftell(ifp);
    if (l < 0) return 1;
    i = fseek(ifp, 0, SEEK_SET);
    if (i < 0) return 1;
    ofp = fopen(argv[2], "wb+");
    if (!ofp) return 1;
    fprintf(ofp, "#define %s_size %d\n\n"
                 "#if defined __GNUC__\n"
                 "__attribute__((aligned (4096)))\n"
                 "#elif defined _MSC_VER\n"
                 "__declspec(align(4096))\n"
                 "#endif\n"
                 "static const unsigned char %s[%s_size+1] = {",
                 argv[3], l,
                 argv[3], argv[3]);
    i = 0;
    while ((c = getc(ifp)) != EOF) {
        if (0 == (i&7)) fprintf(ofp, "\n   ");
        fprintf(ofp, " 0x%02x,", c);
        ++i;
    }
    fprintf(ofp, " 0x00\n};\n\n");
    fclose(ifp);
    fclose(ofp);
    return 0;
}
BC2H_EOF
  "$host_cc" -O2 "$BLD/comgr-host/bc2h.c" -o "$BLD/comgr-host/bc2h"

  cmake -S "$SRC/llvm-project/amd/comgr" -B "$BLD/comgr" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" \
    -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM" \
    -DCMAKE_INSTALL_RPATH=/opt/rocm/lib \
    -DCMAKE_PREFIX_PATH="$TARGET_LLVM;$TARGET_ROCM" \
    -DLLVM_DIR="$TARGET_LLVM/lib/cmake/llvm" \
    -DClang_DIR="$TARGET_LLVM/lib/cmake/clang" \
    -DLLD_DIR="$TARGET_LLVM/lib/cmake/lld" \
    -DAMDDeviceLibs_DIR="$TARGET_ROCM/lib/cmake/AMDDeviceLibs" \
    -DCOMGR_HOST_BC2H="$BLD/comgr-host/bc2h" \
    -DCOMGR_HOST_CLANG="$HOST_LLVM/bin/clang" \
    -DBUILD_TESTING=OFF
  cmake --build "$BLD/comgr" --parallel "$JOBS"
  cmake --install "$BLD/comgr"
}

stage_hipcc() {
  log "Cross-building hipcc"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/llvm-project/.git" ] || die "Run fetch stage first"
  cmake -S "$SRC/llvm-project/amd/hipcc" -B "$BLD/hipcc" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" \
    -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM" \
    -DCMAKE_INSTALL_RPATH=/opt/rocm/lib \
    -DROCM_DIR="$TARGET_ROCM/share/rocm/cmake"
  cmake --build "$BLD/hipcc" --parallel "$JOBS"
  cmake --install "$BLD/hipcc"

  # Build a second, host-native HIPCC frontend. It uses host Clang to drive
  # AArch64 compilation later; never try to execute TARGET_ROCM/bin/hipcc on
  # this x86_64 builder.
  local host_clang host_clangxx host_hipcc_build
  host_clang=$(command -v clang) || die "Missing host Clang for native HIPCC frontend"
  host_clangxx=$(command -v clang++) || die "Missing host Clang++ for native HIPCC frontend"
  host_hipcc_build="$BLD/host-hipcc-system-clang"

  log "Checking host Clang/libstdc++ compatibility for native HIPCC frontend"
  cat > "$BLD/host-hipcc-libstdcxx-probe.cpp" <<'EOF_HOST_HIPCC_PROBE'
#include <cstdint>
#include <regex>
#include <string>
int main() {
  std::string value = "gfx906";
  return std::regex_match(value, std::regex("[a-z0-9]+")) ? 0 : 1;
}
EOF_HOST_HIPCC_PROBE
  "$host_clangxx" -std=c++17 -fsyntax-only "$BLD/host-hipcc-libstdcxx-probe.cpp" \
    || die "System host Clang cannot parse the host libstdc++ regex headers"

  # The host-native driver is a small executable; compile it with the system
  # host Clang instead of ROCm 6.3.3's bundled LLVM 18 Clang. On hosts with
  # GCC 16 libstdc++ headers, LLVM 18 hits an upstream __normal_iterator /
  # <regex> parsing failure. The resulting driver still invokes the separately
  # built HOST_LLVM Clang for actual AArch64 HIP compilation at runtime.
  log "Building host-runnable HIPCC frontend into $HOST_ROCM"
  cmake -S "$SRC/llvm-project/amd/hipcc" -B "$host_hipcc_build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$host_clang" \
    -DCMAKE_CXX_COMPILER="$host_clangxx" \
    -DCMAKE_CXX_FLAGS="-include cstdint" \
    -DCMAKE_INSTALL_PREFIX="$HOST_ROCM" \
    -DCMAKE_INSTALL_RPATH="$HOST_ROCM/lib" \
    -DROCM_DIR="$HOST_ROCM/share/rocm/cmake"
  cmake --build "$host_hipcc_build" --parallel "$JOBS"
  cmake --install "$host_hipcc_build"
  [ -x "$HOST_ROCM/bin/hipcc" ] || die "Host-native HIPCC driver was not installed"
  grep -q 'Machine:.*X86-64' < <(readelf -h "$HOST_ROCM/bin/hipcc") \
    || die "Host HIPCC driver is not an x86_64 executable: $HOST_ROCM/bin/hipcc"
}

stage_rocr() {
  log "Cross-building ROCR Runtime"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/ROCR-Runtime/.git" ] || die "Run fetch stage first"
  cmake -S "$SRC/ROCR-Runtime" -B "$BLD/ROCR-Runtime" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" \
    -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM" \
    -DCMAKE_INSTALL_RPATH=/opt/rocm/lib \
    -DLLVM_DIR="$TOOLCHAIN_DIR/host-llvm-cmake" \
    -DClang_DIR="$TOOLCHAIN_DIR/host-llvm-cmake" \
    -DIMAGE_SUPPORT=OFF \
    -DBUILD_SHARED_LIBS=ON \
    -DHSA_DEP_ROCPROFILER_REGISTER=OFF
  cmake --build "$BLD/ROCR-Runtime" --parallel "$JOBS"
  cmake --install "$BLD/ROCR-Runtime"
}

stage_rocminfo() {
  log "Cross-building rocminfo"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/rocminfo/.git" ] || die "Run fetch stage first"
  cmake -S "$SRC/rocminfo" -B "$BLD/rocminfo" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DROCRTST_BLD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" \
    -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM" \
    -DCMAKE_PREFIX_PATH="$TARGET_ROCM" \
    -Dhsa-runtime64_DIR="$TARGET_ROCM/lib/cmake/hsa-runtime64" \
    -DCMAKE_INSTALL_RPATH=/opt/rocm/lib
  cmake --build "$BLD/rocminfo" --parallel "$JOBS"
  cmake --install "$BLD/rocminfo"
}

stage_compiler_rt() {
  log "Cross-building standalone ARM64 compiler-rt builtins"
  [ "$CROSS_COMPILER" = clang ] || die "compiler-rt stage currently requires CROSS_COMPILER=clang"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/llvm-project/.git" ] || die "Run fetch stage first"
  [ -d "$TARGET_LLVM/lib/clang" ] || die "Run target_llvm stage first"
  [ -d "$HOST_LLVM/lib/clang" ] || die "Run host_llvm stage first"

  local res_dir res_ver host_res_dir host_res_ver installed_rt target_rt machines host_reported_rt compiler_rt_tc compiler_rt_build gcc_dir
  res_dir=$(find "$TARGET_LLVM/lib/clang" -mindepth 1 -maxdepth 1 -type d | sort | head -n1)
  [ -n "$res_dir" ] || die "Could not detect Clang resource dir under $TARGET_LLVM/lib/clang"
  res_ver=$(basename "$res_dir")
  host_res_dir=$(find "$HOST_LLVM/lib/clang" -mindepth 1 -maxdepth 1 -type d | sort | head -n1)
  [ -n "$host_res_dir" ] || die "Could not detect host Clang resource directory"
  host_res_ver=$(basename "$host_res_dir")
  [ "$host_res_ver" = "$res_ver" ] || die "Host/target Clang resource versions differ: host=$host_res_ver target=$res_ver"
  gcc_dir="$SYSROOT/usr/lib/gcc/aarch64-linux-gnu/13"
  compiler_rt_tc="$TOOLCHAIN_DIR/compiler-rt-aarch64-toolchain.cmake"
  compiler_rt_build="$BLD/compiler-rt-builtins-hostclang"
  cat > "$compiler_rt_tc" <<EOF_RT_TC
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_SYSROOT "$SYSROOT")
set(CMAKE_FIND_ROOT_PATH "$SYSROOT")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE NEVER)
set(CMAKE_C_COMPILER "$HOST_LLVM/bin/clang")
set(CMAKE_C_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_ASM_COMPILER "$HOST_LLVM/bin/clang")
set(CMAKE_ASM_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_C_FLAGS_INIT "--gcc-install-dir=$gcc_dir")
set(CMAKE_ASM_FLAGS_INIT "--gcc-install-dir=$gcc_dir")
EOF_RT_TC
  for tool in llvm-ar llvm-nm llvm-ranlib llvm-config; do [ -x "$HOST_LLVM/bin/$tool" ] || die "Missing host LLVM tool: $HOST_LLVM/bin/$tool"; done

  cmake -S "$SRC/llvm-project/compiler-rt/lib/builtins" -B "$compiler_rt_build" -G Ninja     -DCMAKE_BUILD_TYPE=Release     -DCMAKE_TOOLCHAIN_FILE="$compiler_rt_tc"     -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY     -DLLVM_DIR="$HOST_LLVM/lib/cmake/llvm" -DLLVM_CMAKE_DIR="$HOST_LLVM" -DCMAKE_AR="$HOST_LLVM/bin/llvm-ar" -DCMAKE_NM="$HOST_LLVM/bin/llvm-nm" -DCMAKE_RANLIB="$HOST_LLVM/bin/llvm-ranlib"     -DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=OFF     -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON     -DCOMPILER_RT_OS_DIR=linux     -DCOMPILER_RT_INSTALL_PATH="$host_res_dir" -DCOMPILER_RT_INSTALL_LIBRARY_DIR="$host_res_dir/lib/linux" -DCMAKE_INSTALL_PREFIX="$host_res_dir"
  cmake --build "$compiler_rt_build" --parallel "$JOBS"
  cmake --install "$compiler_rt_build"

  installed_rt="$host_res_dir/lib/linux/libclang_rt.builtins-aarch64.a"
  [ -f "$installed_rt" ] || die "Missing installed ARM64 builtins archive: $installed_rt"
  machines=$(readelf -h "$installed_rt" | awk '/Machine:/ {print $2}' | sort -u)
  [ "$machines" = AArch64 ] || die "Expected only AArch64 compiler-rt members in $installed_rt, got: $machines"
  host_reported_rt=$("$HOST_LLVM/bin/clang" --target=aarch64-linux-gnu -print-libgcc-file-name --rtlib=compiler-rt)
  [ "$host_reported_rt" = "$installed_rt" ] || die "Host Clang reports unexpected compiler-rt path: $host_reported_rt"

  target_rt="$res_dir/lib/linux/libclang_rt.builtins-aarch64.a"
  mkdir -p "$(dirname "$target_rt")"
  install -m 0644 "$installed_rt" "$target_rt"
  [ "$(sha256sum "$installed_rt" | awk '{print $1}')" = "$(sha256sum "$target_rt" | awk '{print $1}')" ] || die "Host/target compiler-rt archive copy mismatch"
  log "Builtins installed for host Clang at $installed_rt and staged for target Clang at $target_rt"
}

stage_hip() {
  log "Cross-building HIP runtime (clr + HIP)"
  [ "$CROSS_COMPILER" = clang ] || die "HIP stage currently requires CROSS_COMPILER=clang"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -d "$SRC/HIP/.git" ] || die "Run fetch stage first"
  [ -d "$SRC/clr/.git" ] || die "Run fetch stage first"
  [ -x "$HOST_VENV/bin/python" ] || die "Run host_venv stage first"
  [ -x "$HOST_LLVM/bin/clang" ] || die "Run host_llvm stage first"
  [ -x "$HOST_LLVM/bin/llvm-mc" ] || die "Run host_llvm stage first"
  [ -f "$SYSROOT/.mi50-gl-dev-overlay.json" ] || die "Run gl_dev_overlay stage first"
  [ -f "$SYSROOT/usr/include/GL/gl.h" ] || die "OpenGL headers are missing from the sysroot"
  [ -f "$SYSROOT/usr/include/GL/glext.h" ] || die "OpenGL extension headers are missing from the sysroot"
  [ -f "$SYSROOT/usr/include/GL/glx.h" ] || die "GLX headers are missing from the sysroot"
  [ -f "$SYSROOT/usr/include/EGL/egl.h" ] || die "EGL headers are missing from the sysroot"
  [ -f "$SYSROOT/usr/include/EGL/eglext.h" ] || die "EGL extension headers are missing from the sysroot"
  [ -f "$SYSROOT/usr/include/EGL/eglplatform.h" ] || die "EGL platform headers are missing from the sysroot"
  [ -e "$SYSROOT/usr/lib/aarch64-linux-gnu/libGL.so" ] || die "OpenGL development linker symlink is missing"
  [ -e "$SYSROOT/usr/lib/aarch64-linux-gnu/libEGL.so" ] || die "EGL development linker symlink is missing"
  [ -f "$HOST_LLVM/lib/clang/18/lib/linux/libclang_rt.builtins-aarch64.a" ] || die "Run compiler_rt stage first (host compiler-rt archive missing)"
  [ -f "$TARGET_LLVM/lib/clang/18/lib/linux/libclang_rt.builtins-aarch64.a" ] || die "Run compiler_rt stage first (target compiler-rt archive missing)"
  [ -f "$TARGET_ROCM/lib/cmake/amd_comgr/amd_comgr-config.cmake" ] || die "Run comgr stage first"
  [ -f "$TARGET_ROCM/lib/cmake/hsa-runtime64/hsa-runtime64-config.cmake" ] || die "Run rocr stage first"
  [ -x "$TARGET_ROCM/bin/hipconfig" ] || die "Run hipcc stage first"
  apply_patch_idempotent "$SRC/clr" "$REPO_ROOT/patches/0005-clr-cross-host-tools-and-hip-config.patch"
  apply_patch_idempotent "$SRC/HIP" "$REPO_ROOT/patches/0006-hip-lang-config-cross-target.patch"
  apply_patch_idempotent "$SRC/clr" "$REPO_ROOT/patches/0007-clr-aarch64-memory-barriers.patch"
  apply_clr_hip_graph_api_patch "$SRC/clr"
  MI50_CLR_SOURCE="$SRC/clr" python3 "$REPO_ROOT/tests/test-rocm-arm64-cross-version-script.py"

  local clr_shim="$BLD/clr-host-llvm-cmake" gcc_dir="$SYSROOT/usr/lib/gcc/aarch64-linux-gnu/13"
  mkdir -p "$clr_shim"
  cat > "$clr_shim/rocm-hiprtc-clang" <<EOF_WRAP
#!/usr/bin/env bash
exec "$HOST_LLVM/bin/clang" --target=aarch64-linux-gnu --sysroot="$SYSROOT" --gcc-install-dir="$gcc_dir" "\$@"
EOF_WRAP
  chmod +x "$clr_shim/rocm-hiprtc-clang"
  cat > "$clr_shim/LLVMConfig.cmake" <<EOF_CMAKE
set(LLVM_FOUND TRUE)
if(NOT TARGET llvm-mc)
  add_executable(llvm-mc IMPORTED GLOBAL)
  set_target_properties(llvm-mc PROPERTIES IMPORTED_LOCATION "$HOST_LLVM/bin/llvm-mc")
endif()
EOF_CMAKE
  cat > "$clr_shim/ClangConfig.cmake" <<EOF_CMAKE
set(Clang_FOUND TRUE)
set(CLANG_FOUND TRUE)
if(NOT TARGET clang)
  add_executable(clang IMPORTED GLOBAL)
  set_target_properties(clang PROPERTIES IMPORTED_LOCATION "$clr_shim/rocm-hiprtc-clang")
endif()
EOF_CMAKE

  PATH="$HOST_VENV/bin:$PATH" cmake -S "$SRC/clr" -B "$BLD/clr" -G Ninja     -DCMAKE_BUILD_TYPE=Release     -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake"     -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM"     -DCMAKE_INSTALL_RPATH=/opt/rocm/lib     -DCMAKE_PREFIX_PATH="$TARGET_ROCM"     -DPython3_EXECUTABLE="$HOST_VENV/bin/python"     -DLLVM_DIR="$clr_shim"     -DClang_DIR="$clr_shim"     -Damd_comgr_DIR="$TARGET_ROCM/lib/cmake/amd_comgr"     -Dhsa-runtime64_DIR="$TARGET_ROCM/lib/cmake/hsa-runtime64"     -DHIPRTC_MC_TRIPLE=aarch64-linux-gnu -DAMD_OPENCL_INCLUDE_DIR="$SRC/clr/opencl/khronos/headers/opencl2.2/CL"     -DCPP_EXTRA_C_FLAGS="--target=aarch64-linux-gnu;--sysroot=$SYSROOT;--gcc-install-dir=$gcc_dir"     -DCLR_BUILD_HIP=ON     -DCLR_BUILD_OCL=OFF     -DHIP_PLATFORM=amd     -DHIP_COMMON_DIR="$SRC/HIP"     -DHIPCC_BIN_DIR="$TARGET_ROCM/bin"     -DHIP_ENABLE_ROCPROFILER_REGISTER=OFF     -D__HIP_ENABLE_PCH=OFF     -DROCM_PATH="$TARGET_ROCM"
  PATH="$HOST_VENV/bin:$PATH" cmake --build "$BLD/clr" --parallel "$JOBS"

  local hiprtc_obj="$BLD/clr/hipamd/src/hiprtc/hip_rtc_gen/hipRTC_header.o"
  [ -f "$hiprtc_obj" ] || die "Missing generated HIPRTC object: $hiprtc_obj"
  grep -q "AArch64" < <(readelf -h "$hiprtc_obj") || die "HIPRTC object is not AArch64: $hiprtc_obj"
  [ -s "$BLD/clr/hipamd/new_header.h.i" ] || die "HIP profiling API preprocessed header was not generated"
  prof_commands=$(ninja -C "$BLD/clr" -t commands gen-prof-api-str-header)
  grep -Fq -- "--target=aarch64-linux-gnu" <<<"$prof_commands" || die "Profiling-header preprocessing command lacks the AArch64 target flag"
  grep -Fq -- "--sysroot=$SYSROOT" <<<"$prof_commands" || die "Profiling-header preprocessing command lacks the Noble sysroot flag"

  PATH="$HOST_VENV/bin:$PATH" cmake --install "$BLD/clr"
}

check_elf_tree() {
  python3 - "$1" "$SYSROOT" "$TARGET_ROCM" <<'PY'
import os, re, subprocess, sys
scan = os.path.abspath(sys.argv[1])
sysroot = os.path.realpath(sys.argv[2])
target = os.path.realpath(sys.argv[3])
roots = (sysroot, target)
search = [
    os.path.join(target, 'lib'), os.path.join(target, 'lib64'),
    os.path.join(sysroot, 'lib/aarch64-linux-gnu'),
    os.path.join(sysroot, 'usr/lib/aarch64-linux-gnu'),
    os.path.join(sysroot, 'lib'), os.path.join(sysroot, 'usr/lib'),
]
limits = {'GLIBC': (2, 39), 'GLIBCXX': (3, 4, 32), 'CXXABI': (1, 3, 14)}

def readelf(*args):
    return subprocess.check_output(['readelf', *args], text=True, stderr=subprocess.STDOUT)

def inside(path):
    real = os.path.realpath(path)
    return any(os.path.commonpath((real, root)) == root for root in roots)

def version_tuple(value):
    return tuple(int(part) for part in value.split('.'))

def resolve(soname, rpath_dirs=()):
    for directory in (*rpath_dirs, *search):
        candidate = os.path.join(directory, soname)
        if not os.path.lexists(candidate):
            continue
        real = os.path.realpath(candidate)
        if inside(real) and os.path.isfile(real):
            return real
    return None

def check_one(path, seen, allow_entry=False):
    path = os.path.realpath(path)
    if not allow_entry and not inside(path):
        raise RuntimeError(f'object escaped target/sysroot roots: {path}')
    header = readelf('-h', path)
    if 'ELF64' not in header or 'AArch64' not in header:
        raise RuntimeError(f'{path}: expected ELF64 AArch64')
    in_sysroot = os.path.commonpath((path, sysroot)) == sysroot
    if not in_sysroot:
        versions = readelf('-V', path)
        needs_section = versions.split("Version definition section", 1)[0]
        if "Version needs section" in versions:
            needs_section = versions.split("Version needs section", 1)[1].split("Version definition section", 1)[0]
        for namespace, ceiling in limits.items():
            for match in re.finditer(rf'\b{namespace}_(\d+(?:\.\d+)*)\b', needs_section):
                found = version_tuple(match.group(1))
                if found > ceiling:
                    raise RuntimeError(f'{path}: {namespace}_{match.group(1)} exceeds Noble ceiling {ceiling}')
    dynamic = readelf('-d', path)
    origin = os.path.dirname(path)
    rpath_dirs = []
    for line in dynamic.splitlines():
        if '(RPATH)' in line or '(RUNPATH)' in line:
            match = re.search(r'\[(.*?)\]', line)
            if match:
                val = match.group(1)
                if any(bad in val for bad in ('/home/', '/run/media/', '/usr/lib/x86_64')):
                    raise RuntimeError(f'{path}: build-host path leaked into {line.strip()}')
                for entry in val.split(':'):
                    if not entry:
                        continue
                    expanded = entry.replace('${ORIGIN}', origin).replace('$ORIGIN', origin)
                    if os.path.isabs(expanded):
                        real_dir = os.path.realpath(expanded)
                        if inside(real_dir) and os.path.isdir(real_dir):
                            rpath_dirs.append(real_dir)
    for line in dynamic.splitlines():
        if '(NEEDED)' in line:
            match = re.search(r'Shared library: \[([^]]+)\]', line)
            if match:
                dep = resolve(match.group(1), rpath_dirs)
                if dep is None:
                    raise RuntimeError(f'{path}: DT_NEEDED {match.group(1)} not found inside target/sysroot roots')
                if dep not in seen:
                    seen.add(dep)
                    check_one(dep, seen)

if os.path.isfile(scan):
    candidates = [scan]
else:
    candidates = []
    for directory, _, files in os.walk(scan):
        for name in files:
            path = os.path.join(directory, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, 'rb') as stream:
                    if stream.read(4) == b'\x7fELF':
                        candidates.append(path)
            except OSError:
                pass
if not candidates:
    raise RuntimeError(f'no ELF files found under {scan}')

host_candidates = []
device_candidates = []
for path in candidates:
    header = readelf('-h', path)
    if re.search(r'Machine:\s*(?:AMD GPU|AMDGPU)\b', header, re.IGNORECASE):
        # Tensile/AMDGPU code objects are ELF files too, but are not host
        # libraries and must not enter the AArch64 DT_NEEDED dependency walk.
        device_candidates.append(path)
    elif 'ELF64' in header and 'AArch64' in header:
        host_candidates.append(path)
    else:
        machine = next((line.strip() for line in header.splitlines() if 'Machine:' in line), 'unknown machine')
        raise RuntimeError(f'{path}: unexpected ELF object ({machine}); expected AArch64 host ELF or AMDGPU code object')

if not host_candidates:
    raise RuntimeError(f'no ELF64 AArch64 host objects found under {scan}')
seen = set(os.path.realpath(path) for path in host_candidates)
allow_top = os.path.isfile(scan)
for path in host_candidates:
    check_one(path, seen, allow_entry=allow_top)
print(
    f'ELF verification passed: {len(host_candidates)} AArch64 host ELF object(s), '
    f'{len(device_candidates)} AMDGPU device code object(s); '
    f'{len(seen)} host ELF objects including recursively resolved dependencies'
)
PY
}

prepare_hip_glibc_compat_overlay() {
  local overlay_root=$1
  local source_header="$SYSROOT/usr/include/aarch64-linux-gnu/bits/math-vector.h"
  [ -f "$source_header" ] || die "Missing Noble AArch64 glibc math-vector header: $source_header"

  python3 - "$source_header" "$overlay_root/bits/math-vector.h" <<'PY_HIP_GLIBC'
from pathlib import Path
import re
import sys

source_header = Path(sys.argv[1])
overlay_header = Path(sys.argv[2])
content = source_header.read_text()
pattern = re.compile(
    r"(?m)^(?P<indent>[ \t]*)#if __GNUC_PREREQ\(10, 0\) \|\| __glibc_clang_prereq\(11, 0\)$"
)
replacement = (
    r"\g<indent>#if (__GNUC_PREREQ(10, 0) || __glibc_clang_prereq(11, 0))"
    + " \\" + "\n"
    + r"\g<indent>  && !defined(__HIP_DEVICE_COMPILE__)"
)
updated, count = pattern.subn(replacement, content)
if count != 1:
    raise SystemExit(
        "Expected exactly one AArch64 glibc SVE declaration guard; "
        f"found {count} in {source_header}"
    )
if "__HIP_DEVICE_COMPILE__" not in updated:
    raise SystemExit("HIP device guard was not added to the overlay header")
overlay_header.parent.mkdir(parents=True, exist_ok=True)
overlay_header.write_text(updated)
print(f"Prepared HIP-only glibc math-vector overlay: {overlay_header}")
PY_HIP_GLIBC
}

# ---- rocBLAS (with gfx906 Tensile kernels) and hipBLAS -----------------------
# These follow build-rocm-aarch64.sh's native rocBLAS/hipBLAS configuration.
# HIP sources are compiled by the host ROCm Clang for an AArch64 host and a
# gfx906 device, with the same flags as the verify stage's HIP smoke build.
# Tensile runs on the build host: it generates gfx906 code objects only, with
# the same compiler wrapper, the host LLVM assembler and the offload bundler.
MSGPACK_TAG=cpp-6.1.0
MSGPACK_COMMIT=8c602e8579c7e7d65d6f9c6703c9699db3fb0488
ROCBLAS_COMMIT=8ebd6c11c40b7cd785c78d8d5a032e37dc913924
TENSILE_COMMIT=aca95d1743c243dd0dd0c8b924608bc915ce1ae7
HIPBLAS_COMMON_COMMIT=c0815cfbff6aa29d2640a624db5175c36e00b046
HIPBLAS_COMMIT=e75831fa5e92638c8473bd01aea65a3df181d041
BLAS_TOOLCHAIN="$TOOLCHAIN_DIR/aarch64-noble-hip-toolchain.cmake"
MSGPACK_PREFIX="$TOOLCHAIN_DIR/msgpack-cxx"

verify_blas_repo_pin() {
  local name=$1 expected=$2 actual status
  [ -d "$SRC/$name/.git" ] || die "Missing pinned source checkout: $SRC/$name"
  actual=$(git -C "$SRC/$name" rev-parse HEAD) || die "Cannot resolve $name source commit"
  [ "$actual" = "$expected" ] || die "$name source is $actual, expected pinned commit $expected"
  status=$(git -C "$SRC/$name" status --porcelain --untracked-files=all) || die "Cannot inspect $name source status"
  [ -z "$status" ] || die "$name source checkout is dirty; refusing to build from an unpinned working tree"
}

stage_blas_fetch() {
  log "Fetching pinned rocBLAS, Tensile, hipBLAS-common, hipBLAS ($TAG) and msgpack-c ($MSGPACK_TAG)"
  ensure_work_root_safe
  clone_rocm_repo rocBLAS rocBLAS "$ROCBLAS_COMMIT"
  clone_rocm_repo Tensile Tensile "$TENSILE_COMMIT"
  clone_rocm_repo hipBLAS-common hipBLAS-common "$HIPBLAS_COMMON_COMMIT"
  clone_rocm_repo hipBLAS hipBLAS "$HIPBLAS_COMMIT"
  verify_blas_repo_pin rocBLAS "$ROCBLAS_COMMIT"
  verify_blas_repo_pin Tensile "$TENSILE_COMMIT"
  verify_blas_repo_pin hipBLAS-common "$HIPBLAS_COMMON_COMMIT"
  verify_blas_repo_pin hipBLAS "$HIPBLAS_COMMIT"
  # rocBLAS pins the exact Tensile commit; verify the source manifest too.
  local tensile_pin
  tensile_pin=$(tr -d '[:space:]' < "$SRC/rocBLAS/tensile_tag.txt")
  [ "$tensile_pin" = "$TENSILE_COMMIT" ] || die "rocBLAS tensile_tag.txt pins $tensile_pin, expected $TENSILE_COMMIT"
  local dir="$SRC/msgpack-c"
  if [ -e "$dir" ] && [ ! -d "$dir/.git" ]; then die "Source path exists but is not a Git checkout: $dir"; fi
  if [ ! -d "$dir/.git" ]; then
    git clone --depth 1 --branch "$MSGPACK_TAG" https://github.com/msgpack/msgpack-c.git "$dir"
  fi
  verify_blas_repo_pin msgpack-c "$MSGPACK_COMMIT"
}

stage_msgpack() {
  log "Installing header-only msgpack-cxx $MSGPACK_TAG (no Boost) for Tensile's host library"
  [ -d "$SRC/msgpack-c/.git" ] || die "Run blas_fetch stage first"
  verify_blas_repo_pin msgpack-c "$MSGPACK_COMMIT"
  cmake -S "$SRC/msgpack-c" -B "$BLD/msgpack-c" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$MSGPACK_PREFIX" \
    -DMSGPACK_USE_BOOST=OFF \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DMSGPACK_BUILD_TESTS=OFF \
    -DMSGPACK_BUILD_EXAMPLES=OFF \
    -DMSGPACK_BUILD_DOCS=OFF
  cmake --install "$BLD/msgpack-c"
  [ -f "$MSGPACK_PREFIX/include/msgpack.hpp" ] || die "msgpack-cxx headers were not installed"
}

# hip-config.cmake otherwise runs the target's AArch64 hipconfig to learn the
# platform, which cannot run on the build host; HIP_PLATFORM=amd is set instead.
# Writes the AArch64+gfx906 HIP compiler wrappers and a toolchain file that
# uses them, then exports the environment Tensile needs.
prepare_blas_toolchain() {
  [ "$CROSS_COMPILER" = clang ] || die "rocBLAS/hipBLAS stages require CROSS_COMPILER=clang"
  [ -f "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake" ] || die "Run toolchain stage first"
  [ -x "$HOST_LLVM/bin/clang++" ] || die "Run host_llvm stage first"
  [ -x "$HOST_LLVM/bin/clang-offload-bundler" ] || die "Host LLVM has no clang-offload-bundler"
  [ -f "$TARGET_ROCM/lib/cmake/hip/hip-config.cmake" ] || die "Run hip stage first"
  [ -d "$TARGET_ROCM/amdgcn/bitcode" ] || die "Missing gfx906 device bitcode: $TARGET_ROCM/amdgcn/bitcode"
  local gcc_dir="$SYSROOT/usr/lib/gcc/aarch64-linux-gnu/13" wrap_dir="$BLD/blas-cross-bin"
  local overlay="$BLD/blas-hip-glibc-include" fortran_path fortran_target fortran_wrap tool
  [ -d "$gcc_dir" ] || die "Missing target GCC runtime directory: $gcc_dir"
  fortran_path=$(command -v "$FORTRAN_COMPILER") || die "Missing AArch64 Fortran cross-compiler: $FORTRAN_COMPILER"
  fortran_target=$("$fortran_path" -dumpmachine) || die "Could not identify target for $FORTRAN_COMPILER"
  case "$fortran_target" in
    aarch64*) ;;
    *) die "Fortran compiler targets '$fortran_target', expected AArch64" ;;
  esac
  prepare_hip_glibc_compat_overlay "$overlay"
  mkdir -p "$wrap_dir"
  for tool in clang clang++; do
    cat > "$wrap_dir/aarch64-hip-$tool" <<EOF_WRAP
#!/usr/bin/env bash
exec "$HOST_LLVM/bin/$tool" --target=aarch64-linux-gnu --sysroot="$SYSROOT" --gcc-install-dir="$gcc_dir" -stdlib=libstdc++ --rocm-path="$TARGET_ROCM" -I"$overlay" "\$@"
EOF_WRAP
    chmod +x "$wrap_dir/aarch64-hip-$tool"
  done
  # Same as clang++ but without -stdlib for C.
  sed -i 's/ -stdlib=libstdc++//' "$wrap_dir/aarch64-hip-clang"
  fortran_wrap="$wrap_dir/aarch64-hip-gfortran"
  cat > "$fortran_wrap" <<EOF_FORTRAN
#!/usr/bin/env bash
set -euo pipefail
compile_only=0
for arg in "\$@"; do
  case "\$arg" in
    -c|-S|-E) compile_only=1 ;;
  esac
done
if [ "\$compile_only" -eq 1 ]; then
  exec "$fortran_path" --sysroot="$SYSROOT" "\$@"
fi
# GCC's AArch64 driver has built-in host cross-library paths. Prepend the
# Noble directories so its implicit -lc resolves the target libc linker script.
exec "$fortran_path" --sysroot="$SYSROOT" "\$@" \
  -L"$SYSROOT/usr/lib/aarch64-linux-gnu" \
  -L"$SYSROOT/lib/aarch64-linux-gnu"
EOF_FORTRAN
  chmod +x "$fortran_wrap"
  {
    printf 'include("%s")\n' "$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake"
    printf 'set(CMAKE_C_COMPILER "%s")\n' "$wrap_dir/aarch64-hip-clang"
    printf 'set(CMAKE_CXX_COMPILER "%s")\n' "$wrap_dir/aarch64-hip-clang++"
    printf 'set(CMAKE_ASM_COMPILER "%s")\n' "$wrap_dir/aarch64-hip-clang"
    printf 'set(CMAKE_Fortran_COMPILER "%s")\n' "$fortran_wrap"
    printf 'list(APPEND CMAKE_FIND_ROOT_PATH "%s")\n' "$MSGPACK_PREFIX"
    printf 'set(CMAKE_EXE_LINKER_FLAGS_INIT "-fuse-ld=lld -Wl,--sysroot=%s -Wl,-rpath-link,%s")\n' "$SYSROOT" "$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib"
    printf 'set(CMAKE_SHARED_LINKER_FLAGS_INIT "-fuse-ld=lld -Wl,--sysroot=%s -Wl,-rpath-link,%s")\n' "$SYSROOT" "$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib"
    printf 'set(CMAKE_MODULE_LINKER_FLAGS_INIT "-fuse-ld=lld -Wl,--sysroot=%s -Wl,-rpath-link,%s")\n' "$SYSROOT" "$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib"
  } > "$BLAS_TOOLCHAIN"
  export BLAS_CXX="$wrap_dir/aarch64-hip-clang++"
  # Tensile (host tool): ROCm root, assembler and bundler from the host LLVM;
  # its kernel compiler resolves to CMAKE_CXX_COMPILER, the wrapper above.
  export TENSILE_ROCM_PATH="$HOST_ROCM"
  export TENSILE_ROCM_ASSEMBLER_PATH="$HOST_LLVM/bin/clang++"
  export TENSILE_ROCM_OFFLOAD_BUNDLER_PATH="$HOST_LLVM/bin/clang-offload-bundler"
}

blas_cmake_args() {
  local rpath_link="$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib"
  local ld_flags="-fuse-ld=lld -Wl,--sysroot=$SYSROOT -Wl,-rpath-link,$rpath_link"
  printf '%s\n' \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$BLAS_TOOLCHAIN" \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_INSTALL_PREFIX="$TARGET_ROCM" \
    -DCMAKE_PREFIX_PATH="$TARGET_ROCM;$MSGPACK_PREFIX" \
    -DCMAKE_INSTALL_RPATH=/opt/rocm/lib \
    "-DCMAKE_EXE_LINKER_FLAGS=$ld_flags" \
    "-DCMAKE_SHARED_LINKER_FLAGS=$ld_flags" \
    "-DCMAKE_MODULE_LINKER_FLAGS=$ld_flags" \
    -DROCM_PATH="$TARGET_ROCM" \
    -Dhip_DIR="$TARGET_ROCM/lib/cmake/hip" \
    -DHIP_PLATFORM=amd \
    -DAMDGPU_TARGETS=gfx906 \
    -DGPU_TARGETS=gfx906
}

stage_hipblas_common() {
  log "Cross-installing hipBLAS-common"
  [ -d "$SRC/hipBLAS-common/.git" ] || die "Run blas_fetch stage first"
  verify_blas_repo_pin hipBLAS-common "$HIPBLAS_COMMON_COMMIT"
  prepare_blas_toolchain
  local args; mapfile -t args < <(blas_cmake_args)
  cmake -S "$SRC/hipBLAS-common" -B "$BLD/hipBLAS-common" -G Ninja "${args[@]}"
  cmake --build "$BLD/hipBLAS-common" --parallel "$JOBS"
  cmake --install "$BLD/hipBLAS-common"
}

stage_rocblas() {
  log "Cross-building rocBLAS with gfx906 Tensile kernels (long)"
  [ -d "$SRC/rocBLAS/.git" ] || die "Run blas_fetch stage first"
  [ -d "$SRC/Tensile/.git" ] || die "Run blas_fetch stage first"
  verify_blas_repo_pin rocBLAS "$ROCBLAS_COMMIT"
  verify_blas_repo_pin Tensile "$TENSILE_COMMIT"
  [ -f "$MSGPACK_PREFIX/include/msgpack.hpp" ] || die "Run msgpack stage first"
  [ -x "$HOST_VENV/bin/python" ] || die "Run host_venv stage first"
  prepare_blas_toolchain
  local args pyver; mapfile -t args < <(blas_cmake_args)
  # rocBLAS installs Tensile into a venv under its build tree; the cross
  # toolchain re-roots package searches into the target, so name the host
  # TensileConfig.cmake directly.
  pyver=$("$HOST_VENV/bin/python" -c 'import sys; print(f"python{sys.version_info[0]}.{sys.version_info[1]}")')
  # Tensile only takes msgpack's include path, not the no-Boost define.
  PATH="$HOST_VENV/bin:$HOST_ROCM/bin:$HOST_LLVM/bin:$PATH" CMAKE_CXX_COMPILER="$BLAS_CXX" cmake -S "$SRC/rocBLAS" -B "$BLD/rocBLAS" -G Ninja "${args[@]}" \
    -DCMAKE_CXX_FLAGS="-DMSGPACK_NO_BOOST" \
    -Dmsgpack_DIR="$MSGPACK_PREFIX/lib/cmake/msgpack-cxx" \
    -DPython3_EXECUTABLE="$HOST_VENV/bin/python" \
    -DBUILD_WITH_TENSILE=ON -DBUILD_WITH_HIPBLASLT=OFF \
    -DTensile_TEST_LOCAL_PATH="$SRC/Tensile" \
    -DTensile_DIR="$BLD/rocBLAS/virtualenv/lib/$pyver/site-packages/Tensile/cmake" \
    -DTensile_ROOT="$BLD/rocBLAS/virtualenv/lib/$pyver/site-packages/Tensile" \
    -DTensile_COMPILER=amdclang++ \
    -DTensile_LIBRARY_FORMAT=msgpack \
    -DTensile_LOGIC=asm_full \
    -DTensile_SEPARATE_ARCHITECTURES=ON \
    -DTensile_LAZY_LIBRARY_LOADING=ON \
    -DTensile_CPU_THREADS="$JOBS" \
    -DBUILD_CLIENTS_TESTS=OFF -DBUILD_CLIENTS_BENCHMARKS=OFF -DBUILD_CLIENTS_SAMPLES=OFF \
    -DBUILD_TESTING=OFF
  PATH="$HOST_VENV/bin:$HOST_ROCM/bin:$HOST_LLVM/bin:$PATH" CMAKE_CXX_COMPILER="$BLAS_CXX" cmake --build "$BLD/rocBLAS" --parallel "$JOBS"
  cmake --install "$BLD/rocBLAS"
  [ -e "$TARGET_ROCM/lib/librocblas.so" ] || die "rocBLAS did not install librocblas.so"
  grep -q 'Machine:.*AArch64' < <(readelf -h "$TARGET_ROCM/lib/librocblas.so") || die "librocblas.so is not AArch64"
  local gfx906_kernel
  gfx906_kernel=$(find "$TARGET_ROCM/lib/rocblas/library" -maxdepth 1 -name '*gfx906*' -print -quit)
  [ -n "$gfx906_kernel" ] \
    || die "rocBLAS installed no gfx906 Tensile kernels under $TARGET_ROCM/lib/rocblas/library"
}

verify_blas_fortran_link() {
  local fortran_wrap="$BLD/blas-cross-bin/aarch64-hip-gfortran"
  local smoke_dir="$BLD/blas-fortran-link-smoke"
  local smoke_src="$smoke_dir/fortran-link-smoke.f90"
  local smoke_obj="$smoke_dir/fortran-link-smoke.o"
  local smoke_so="$smoke_dir/libmi50-fortran-link-smoke.so"
  local smoke_log="$smoke_dir/fortran-link-smoke.gfortran.log"
  local sysroot_lib="$SYSROOT/usr/lib/aarch64-linux-gnu"

  [ -x "$fortran_wrap" ] || die "AArch64 Fortran compiler wrapper is missing: $fortran_wrap"
  [ -f "$sysroot_lib/libc.so" ] || die "Noble sysroot libc linker script is missing: $sysroot_lib/libc.so"
  [ -f "$SYSROOT/lib/ld-linux-aarch64.so.1" ] || die "Noble sysroot AArch64 loader is missing"
  mkdir -p "$smoke_dir"
  cat > "$smoke_src" <<'EOF_FORTRAN_SMOKE'
subroutine mi50_fortran_link_smoke(value)
  integer, intent(out) :: value
  value = 42
end subroutine mi50_fortran_link_smoke
EOF_FORTRAN_SMOKE

  # Arch's cross-GFortran is configured with /usr/aarch64-linux-gnu as its
  # built-in sysroot. Its wrapper puts Noble library directories ahead of the
  # host cross-library defaults for link invocations. Exercise that same driver
  # path here rather than bypassing it with a direct linker invocation.
  log "Compiling and linking the AArch64 Fortran smoke object against Noble glibc"
  if ! "$fortran_wrap" --sysroot="$SYSROOT" -fPIC -O3 -c "$smoke_src" -o "$smoke_obj"; then
    die "AArch64 Fortran object compilation failed"
  fi
  local object_header
  object_header=$(readelf -h "$smoke_obj") || die "Cannot read Fortran smoke object: $smoke_obj"
  grep -q 'Class:.*ELF64' <<<"$object_header" || die "Fortran smoke object is not ELF64: $smoke_obj"
  grep -q 'Machine:.*AArch64' <<<"$object_header" || die "Fortran smoke object is not AArch64: $smoke_obj"

  if ! "$fortran_wrap" --sysroot="$SYSROOT" -fPIC -O3 -shared \
      "$smoke_obj" -o "$smoke_so" -fuse-ld=lld \
      -Wl,--sysroot="$SYSROOT" >"$smoke_log" 2>&1; then
    tail -n 80 "$smoke_log" >&2 || true
    die "AArch64 Fortran shared-link smoke test failed with the Noble sysroot"
  fi
  local header dynamic
  header=$(readelf -h "$smoke_so") || die "Cannot read Fortran link smoke ELF: $smoke_so"
  grep -q 'Class:.*ELF64' <<<"$header" || die "Fortran link smoke output is not ELF64: $smoke_so"
  grep -q 'Machine:.*AArch64' <<<"$header" || die "Fortran link smoke output is not AArch64: $smoke_so"
  dynamic=$(readelf -d "$smoke_so") || die "Cannot read Fortran link smoke dynamic section: $smoke_so"
  grep -Fq 'Shared library: [libc.so.6]' <<<"$dynamic" \
    || die "Fortran smoke link did not record the Noble libc dependency"
  log "AArch64 Fortran wrapper and Noble sysroot LLD shared-link smoke test passed"
}

stage_hipblas() {
  log "Cross-building hipBLAS"
  [ -d "$SRC/hipBLAS/.git" ] || die "Run blas_fetch stage first"
  verify_blas_repo_pin hipBLAS "$HIPBLAS_COMMIT"
  verify_blas_repo_pin hipBLAS-common "$HIPBLAS_COMMON_COMMIT"
  [ -e "$TARGET_ROCM/lib/librocblas.so" ] || die "Run rocblas stage first"
  prepare_blas_toolchain
  verify_blas_fortran_link
  local args fortran_wrap hipblas_build
  mapfile -t args < <(blas_cmake_args)
  fortran_wrap="$BLD/blas-cross-bin/aarch64-hip-gfortran"
  [ -x "$fortran_wrap" ] || die "AArch64 Fortran compiler wrapper is missing: $fortran_wrap"
  # Keep the failed/older cache intact; configure with the wrapper in a fresh
  # build tree so CMake cannot retain /usr/bin/aarch64-linux-gnu-gfortran.
  hipblas_build="$BLD/hipBLAS-noble-fortran"
  cmake -S "$SRC/hipBLAS" -B "$hipblas_build" -G Ninja "${args[@]}" \
    -DCMAKE_Fortran_COMPILER="$fortran_wrap" \
    -DBUILD_WITH_SOLVER=OFF \
    -DBUILD_CLIENTS_TESTS=OFF -DBUILD_CLIENTS_BENCHMARKS=OFF -DBUILD_CLIENTS_SAMPLES=OFF
  cmake --build "$hipblas_build" --parallel "$JOBS"
  cmake --install "$hipblas_build"
  [ -e "$TARGET_ROCM/lib/libhipblas.so" ] || die "hipBLAS did not install libhipblas.so"
  grep -q 'Machine:.*AArch64' < <(readelf -h "$TARGET_ROCM/lib/libhipblas.so") || die "libhipblas.so is not AArch64"
}

stage_blas_verify() {
  log "Verifying installed rocBLAS/hipBLAS AArch64 artifacts and gfx906 Tensile kernels"
  local library path
  for library in rocblas hipblas; do
    path="$TARGET_ROCM/lib/lib${library}.so"
    [ -e "$path" ] || die "Missing installed library: $path"
    grep -q 'Machine:.*AArch64' < <(readelf -h "$path") || die "$path is not AArch64"
    log "Verified AArch64 library: $path"
  done
  local tensile_dir="$TARGET_ROCM/lib/rocblas/library" gfx906_entry
  [ -d "$tensile_dir" ] || die "Missing rocBLAS Tensile library directory: $tensile_dir"
  gfx906_entry=$(find "$tensile_dir" -type f -iname '*gfx906*' -print -quit)
  [ -n "$gfx906_entry" ] || die "No gfx906 Tensile library entry found under $tensile_dir"

  python3 - "$tensile_dir" <<'PY_TENSILE'
from pathlib import Path
import re
import subprocess
import sys

root = Path(sys.argv[1])
device_objects = []
gfx906_objects = []

for path in root.rglob("*"):
    if not path.is_file() or path.is_symlink():
        continue
    try:
        with path.open("rb") as stream:
            if stream.read(4) != b"\x7fELF":
                continue
        header = subprocess.check_output(
            ["readelf", "-h", str(path)], text=True, stderr=subprocess.STDOUT
        )
        if not re.search(r"Machine:\s*(?:AMD GPU|AMDGPU)\b", header, re.IGNORECASE):
            continue
        device_objects.append(path)
        notes = subprocess.check_output(
            ["readelf", "-n", str(path)], text=True, stderr=subprocess.STDOUT
        )
        if (
            "gfx906" in str(path).lower()
            or "gfx906" in notes.lower()
            or re.search(r"AMD:AMDGPU:9:0:[67]\b", notes)
        ):
            gfx906_objects.append(path)
    except (OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Could not inspect Tensile object {path}: {error}")

if not device_objects:
    raise SystemExit(f"No AMDGPU ELF code objects found under {root}")
if not gfx906_objects:
    raise SystemExit(
        "Tensile has a gfx906 manifest entry but no AMDGPU code object "
        "identifies gfx906 by filename or ISA note"
    )

print(
    f"Verified {len(device_objects)} AMDGPU ELF code object(s); "
    f"{len(gfx906_objects)} identify gfx906"
)
for path in gfx906_objects[:5]:
    print(f"[mi50-cross] gfx906 code object: {path}")
PY_TENSILE
  log "Verified gfx906 Tensile manifest: $gfx906_entry"
}

stage_verify() {
  log "Verifying ARM64 ELF, dependency closure, Noble ABI ceilings and QEMU startup"
  [ -x "$TARGET_ROCM/bin/rocminfo" ] || die "Missing $TARGET_ROCM/bin/rocminfo"
  [ -x "$TARGET_ROCM/bin/rocm_agent_enumerator" ] || die "Missing $TARGET_ROCM/bin/rocm_agent_enumerator"
  check_elf_tree "$TARGET_ROCM"

  # Compile and link only through the host-native HIPCC frontend. HIP_PATH
  # selects the target headers/runtime while HIP_CLANG_PATH selects the
  # host-runnable Clang binaries; the resulting program is AArch64.
  local smoke_dir="$BLD/verify-hip-smoke" smoke_bin gcc_dir rpath_link
  local hip_glibc_include_overlay="$BLD/verify-hip-glibc-include"
  smoke_bin="$smoke_dir/hip-smoke"
  gcc_dir="$SYSROOT/usr/lib/gcc/aarch64-linux-gnu/13"
  rpath_link="$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu:$TARGET_ROCM/lib"
  [ -x "$HOST_ROCM/bin/hipcc" ] || die "Missing host-native HIPCC frontend: $HOST_ROCM/bin/hipcc"
  [ -d "$TARGET_ROCM/amdgcn/bitcode" ] || die "Missing gfx906 device bitcode: $TARGET_ROCM/amdgcn/bitcode"
  [ -f "$TARGET_ROCM/include/hip/hip_runtime.h" ] || die "Missing target HIP headers"
  [ -e "$TARGET_ROCM/lib/libamdhip64.so" ] || die "Missing target HIP runtime library"
  [ -d "$gcc_dir" ] || die "Missing target GCC runtime directory: $gcc_dir"
  prepare_hip_glibc_compat_overlay "$hip_glibc_include_overlay"
  mkdir -p "$smoke_dir"
  log "Cross-compiling and linking HIP smoke source with host HIPCC (execution remains hardware-only)"
  HIP_PLATFORM=amd \
  HIP_PATH="$TARGET_ROCM" \
  HIP_ROCCLR_HOME="$TARGET_ROCM" \
  ROCM_PATH="$TARGET_ROCM" \
  HIP_CLANG_PATH="$HOST_LLVM/bin" \
  HIP_LIB_PATH="$TARGET_ROCM/lib" \
  DEVICE_LIB_PATH="$TARGET_ROCM/amdgcn/bitcode" \
  HIPCC_COMPILE_FLAGS_APPEND="--target=aarch64-linux-gnu --sysroot=$SYSROOT --gcc-install-dir=$gcc_dir -stdlib=libstdc++ --rocm-path=$TARGET_ROCM --hip-path=$TARGET_ROCM -I$hip_glibc_include_overlay -I$TARGET_ROCM/include" \
  HIPCC_LINK_FLAGS_APPEND="--target=aarch64-linux-gnu --sysroot=$SYSROOT --gcc-install-dir=$gcc_dir -stdlib=libstdc++ --rocm-path=$TARGET_ROCM --hip-path=$TARGET_ROCM -fuse-ld=lld -Wl,-rpath,/opt/rocm/lib -Wl,-rpath-link,$rpath_link" \
    "$HOST_ROCM/bin/hipcc" --offload-arch=gfx906 \
      "$REPO_ROOT/tests/hip-smoke.hip" -o "$smoke_bin"
  grep -q 'Machine:.*AArch64' < <(readelf -h "$smoke_bin") \
    || die "HIP smoke executable is not AArch64: $smoke_bin"
  grep -q 'libamdhip64\.so' < <(readelf -d "$smoke_bin") \
    || die "HIP smoke executable is not linked against libamdhip64.so"
  check_elf_tree "$smoke_bin"

  if [ "$SKIP_QEMU_SMOKE" = 1 ]; then
    log "SKIP_QEMU_SMOKE=1; QEMU run skipped"
    return
  fi

  local qemu output rc ldpath
  qemu=$(find_qemu) || die "QEMU AArch64 user emulator not found"
  ldpath="$TARGET_ROCM/lib:$SYSROOT/lib/aarch64-linux-gnu:$SYSROOT/usr/lib/aarch64-linux-gnu"
  set +e
  output=$(env -u LD_PRELOAD QEMU_LD_PREFIX="$SYSROOT" LD_LIBRARY_PATH="$ldpath" "$qemu" "$TARGET_ROCM/bin/rocminfo" 2>&1)
  rc=$?
  set -e
  printf '%s\n' "$output"
  if grep -qiE 'error while loading shared libraries|cannot open shared object file|version .*(GLIBC|GLIBCXX)_' <<<"$output"; then
    die "QEMU reported a target dynamic-loader or symbol-version failure"
  fi
  [ "$rc" -lt 128 ] || die "QEMU rocminfo crashed (exit $rc)"
  if [ "$rc" -eq 0 ] && grep -q 'HSA Agents' <<<"$output"; then
    log "QEMU rocminfo startup passed (HSA Agents reported)"
  elif [ "$rc" -eq 1 ] && grep -qE 'Unable to open /dev/kfd read-write:|ROCk module is NOT loaded' <<<"$output"; then
    log "QEMU rocminfo startup passed; expected no-KFD diagnostic received"
  elif [ "$rc" -eq 8 ] \
    && [ -r /dev/kfd ] && [ -w /dev/kfd ] && [ -e /sys/module/amdgpu/initstate ] \
    && grep -q 'ROCk module is loaded' <<<"$output" \
    && grep -q 'HSA_STATUS_ERROR_OUT_OF_RESOURCES' <<<"$output"; then
    local strace_out
    strace_out=$(env -u LD_PRELOAD QEMU_LD_PREFIX="$SYSROOT" LD_LIBRARY_PATH="$ldpath" "$qemu" -strace "$TARGET_ROCM/bin/rocminfo" 2>&1 || true)
    if grep -qE 'openat\(.*"/dev/kfd",.*\) = [0-9]+' <<<"$strace_out" \
      && grep -qE 'ioctl\([0-9]+,\s*(0x80084b01|AMDKFD_IOC_GET_VERSION),.*\) = -1 errno=25\b' <<<"$strace_out"; then
      log "QEMU rocminfo startup passed (reached HSA/libhsakmt KFD init; AMDKFD_IOC_GET_VERSION ioctl 0x80084b01 is unemulated by qemu-user: ENOTTY)"
    else
      die "QEMU rocminfo failed with HSA_STATUS_ERROR_OUT_OF_RESOURCES without matching unemulated KFD ioctl ENOTTY"
    fi
  else
    die "Unexpected QEMU result (exit $rc); expected HSA Agents, known no-KFD diagnostic, or unemulated KFD ioctl ENOTTY"
  fi
}

run_stage() {
  case "$1" in
    preflight) stage_preflight ;;
    sysroot) stage_sysroot ;;
    gl_dev_overlay) stage_gl_dev_overlay ;;
    toolchain) stage_toolchain ;;
    host_venv) stage_host_venv ;;
    fetch) stage_fetch ;;
    rocm_cmake) stage_rocm_cmake ;;
    host_llvm) stage_host_llvm ;;
    device_libs) stage_device_libs ;;
    target_llvm) stage_target_llvm ;;
    comgr) stage_comgr ;;
    hipcc) stage_hipcc ;;
    rocr) stage_rocr ;;
    rocminfo) stage_rocminfo ;;
    compiler_rt) stage_compiler_rt ;;
    hip) stage_hip ;;
    blas_fetch) stage_blas_fetch ;;
    msgpack) stage_msgpack ;;
    hipblas_common) stage_hipblas_common ;;
    rocblas) stage_rocblas ;;
    hipblas) stage_hipblas ;;
    blas_verify) stage_blas_verify ;;
    verify) stage_verify ;;
    *) die "Unknown stage '$1' (valid: ${STAGES[*]})" ;;
  esac
}

main() {
  local mode=from start=preflight only='' arg started=0 stage
  while [ "$#" -gt 0 ]; do
    arg=$1; shift
    case "$arg" in
      --list) printf '%s\n' "${STAGES[@]}"; return 0 ;;
      --only) [ "$#" -gt 0 ] || die "--only requires a stage"; mode=only; only=$1; shift ;;
      -h|--help) usage; return 0 ;;
      *) start=$arg ;;
    esac
  done
  if [ "$mode" = only ]; then run_stage "$only"; return 0; fi
  for stage in "${STAGES[@]}"; do
    [ "$stage" = "$start" ] && started=1
    [ "$started" -eq 1 ] && run_stage "$stage"
  done
  [ "$started" -eq 1 ] || die "Unknown start stage '$start'"
}

main "$@"
