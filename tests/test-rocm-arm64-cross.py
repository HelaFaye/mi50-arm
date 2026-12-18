#!/usr/bin/env python3
"""Static regression checks for the Noble ARM64 ROCm cross-build bootstrap."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "scripts/build-rocm-arm64-cross.sh").read_text()
HSA_SHIM = (ROOT / "experiments/gfx906/hsa_drm_shim.cpp").read_text()
GFX_DISPATCH = (ROOT / "experiments/gfx906/dispatch_gfx906.cpp").read_text()
THEROCK_BUILD = (ROOT / "scripts/build-therock-arm64-gfx906.sh").read_text()
PATCH = (ROOT / "patches/0001-rocminfo-cross-system-processor.patch").read_text()
ROCR_PATCH = (ROOT / "patches/0002-rocr-runtime-aarch64-intrinsics.patch").read_text()
DEVICELIBS_PATCH = (ROOT / "patches/0003-device-libs-cmake4-cmp0053.patch").read_text()
COMGR_PATCH = (ROOT / "patches/0004-comgr-cross-host-tools.patch").read_text()
CLR_PATCH = (ROOT / "patches/0005-clr-cross-host-tools-and-hip-config.patch").read_text()
HIP_LANG_PATCH = (ROOT / "patches/0006-hip-lang-config-cross-target.patch").read_text()
GITIGNORE = (ROOT / ".gitignore").read_text().splitlines()

checks = {
    "ignores only the repository-root build directory": "/build/" in GITIGNORE,
    "patch uses target rather than host processor in rocminfo": (
        "CMAKE_HOST_SYSTEM_PROCESSOR" in PATCH and "CMAKE_SYSTEM_PROCESSOR" in PATCH
    ),
    "preflight requires ld.lld by its executable name": "command -v ld.lld" in SCRIPT,
    "preflight verifies host AMDGPU assembly and AArch64 backend": (
        "amdgcn-amd-amdhsa -mcpu=gfx906" in SCRIPT and "--target=aarch64-linux-gnu" in SCRIPT
    ),
    "workspace mount is verified before creating build directories": (
        "findmnt -T" in SCRIPT and "REQUIRE_MOUNT_POINT" in SCRIPT and "REQUIRED_MOUNT_FSTYPE" in SCRIPT
    ),
    "partial sysroot is never removed automatically": (
        'rm -rf "$SYSROOT"' not in SCRIPT and "refusing to delete or overwrite it" in SCRIPT
    ),
    "sysroot tar extraction does not preserve foreign ownership": "tar --no-same-owner -xf" in SCRIPT,
    "image sysroot mode mounts read-only with noload and cleans up loop device": (
        "SYSROOT_SOURCE_IMG" in SCRIPT and "ro,noload" in SCRIPT and "losetup -d" in SCRIPT
    ),
    "binfmt-free deb overlay verifies sha256 and keeps usrmerge symlinks": (
        "install_noble_deb_overlays" in SCRIPT and "hashlib.sha256" in SCRIPT and "--keep-directory-symlink" in SCRIPT
    ),
    "sysroot permissions normalized before absolute symlinks": (
        'chmod -R u+rwX "$staging"' in SCRIPT and "normalize_sysroot_symlinks \"$staging\"" in SCRIPT
    ),
    "debootstrap and ARM64 chroots use temporary dev+exec bind views": (
        "run_chroot()" in SCRIPT
        and "run_noble_debootstrap()" in SCRIPT
        and "mount -o remount,bind,dev,exec" in SCRIPT
        and 'run_noble_debootstrap "$staging"' in SCRIPT
        and 'sudo chroot "$staging"' not in SCRIPT
    ),
    "ARM64 chroot commands use the target system PATH for dpkg utilities": (
        'sudo chroot "$recovery" /usr/bin/env \\' in SCRIPT
        and "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" in SCRIPT
        and '      "$@"' in SCRIPT
    ),
    "Mesa PPA runtime bootstrap uses the immutable reviewed revision": (
        'MESA_PPA_VERSION="1.7.0+git2611101655.8731041~n~mesarc0"' in SCRIPT
        and 'install_pinned_ppa_runtime "$SYSROOT" "$DOWNLOADS/noble-arm64-debs"' in SCRIPT
        and "PPA-Packages" in SCRIPT
        and "ppa.launchpadcontent.net_ernstp_mesarc_ubuntu_dists_noble_main_binary-arm64_Packages" in SCRIPT
    ),
    "all five Mesa GLVND runtime archives have committed SHA256 pins": all(
        digest in SCRIPT for digest in (
            "4e03d08e2c07ad3677928d44cc0a5c2c61f142d9287078186e3309fd4ce1a2de",
            "61bc2239f49ac722bd515dc5a78681bc15370e8d438eef0bbf93e362a3bc7d96",
            "80dee6c8fc15e6ee335521f14c60129dd8b0a5b218f7518b9ec5d0a8aa5a263f",
            "ed71f15f18535aaf4c21cee61496145924230c5488237d295ee4f8a769f94516",
            "f4b0c14d107e9aae44330e7960a94bba29148885a5494be477904aebf492b307",
        )
    ),
    "GL dev overlay fetches the missing Noble base index atomically and validates XZ": (
        "def ensure_cached_index(path: Path, url: str)" in SCRIPT
        and "ensure_cached_index(\n    NOBLE_INDEX" in SCRIPT
        and "NOBLE_UPDATES_INDEX" not in SCRIPT
        and "lzma.open(temporary, \"rt\", errors=\"replace\")" in SCRIPT
        and "os.replace(temporary, path)" in SCRIPT
    ),
    "X11 development headers match the unchanged Noble base runtime": (
        '("libx11-dev", "noble", X11_BASE_VERSION, "69b028d3917aae9fb44b2c56aa94739c7a1711afd3c86ccc7117dbf63a91c3c3", {"arm64"})' in SCRIPT
        and '"libx11-6": X11_BASE_VERSION' in SCRIPT
        and "X11_UPDATES_VERSION" not in SCRIPT
        and "reconcile_libx11_runtime_metadata" not in SCRIPT
        and "NOBLE_UPDATES_INDEX" not in SCRIPT
        and "reconciled_runtime_packages" not in SCRIPT
    ),
    "Mesa PPA metadata is generated from immutable archive pins, not a live index": (
        "Packages.gz" not in SCRIPT
        and "development_sha256" in SCRIPT
        and "pool/main/libg/libglvnd/" in SCRIPT
        and "PPA-Packages" in SCRIPT
    ),
    "Mesa runtime archive paths expand shell variables": (
        'for package in "${runtime_packages[@]}"; do' in SCRIPT
        and 'archive="$deb_cache/${package}_${MESA_PPA_VERSION}_arm64.deb"' in SCRIPT
        and '/var/cache/apt/archives/libgl1_${MESA_PPA_VERSION}_arm64.deb' in SCRIPT
    ),
    "temporary chroot views work under root-owned /mnt and clean nested mounts": (
        "sudo mktemp -d /mnt/mi50-arm64-chroot." in SCRIPT
        and "sudo mktemp -d /mnt/mi50-arm64-debootstrap." in SCRIPT
        and 'sudo mountpoint -q "$recovery"' in SCRIPT
        and 'sudo umount --recursive "$recovery"' in SCRIPT
        and 'sudo rmdir "$recovery"' in SCRIPT
        and "shellcheck disable=SC2317,SC2329" in SCRIPT
    ),
    "sysroot includes GCC 13 C++ runtime and ROCR dependencies": (
        "libstdc++-13-dev" in SCRIPT and "libgcc-13-dev" in SCRIPT and "libdrm-dev" in SCRIPT
    ),
    "minimal imported executable shims avoid host LLVM dependency graph": (
        "LLVMConfig.cmake" in SCRIPT and "ClangConfig.cmake" in SCRIPT
        and "add_executable(llvm-objcopy IMPORTED GLOBAL)" in SCRIPT
        and "add_executable(clang IMPORTED GLOBAL)" in SCRIPT
    ),
    "CMake packages, libraries and headers are isolated to declared roots": (
        "set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)" in SCRIPT
        and "set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)" in SCRIPT
        and "set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)" in SCRIPT
        and 'set(ENV{PKG_CONFIG_PATH} "")' in SCRIPT
    ),
    "Clang uses Noble GCC 13 and linker-only lld flags": (
        "--gcc-install-dir=$gcc_dir" in SCRIPT
        and "CMAKE_C_FLAGS_INIT \"--gcc-install-dir=$gcc_dir\"" in SCRIPT
        and "-fuse-ld=lld" in SCRIPT
    ),
    "rocminfo Release mode and target-processor patch are applied": (
        "-DROCRTST_BLD_TYPE=Release" in SCRIPT
        and "0001-rocminfo-cross-system-processor.patch" in SCRIPT
    ),
    "ROCR AArch64 intrinsics patch is wired into fetch and emits dsb st and yield": (
        "0002-rocr-runtime-aarch64-intrinsics.patch" in SCRIPT
        and "CpuPause" in ROCR_PATCH
        and "StoreFence" in ROCR_PATCH
        and "dsb st" in ROCR_PATCH
        and "yield" in ROCR_PATCH
    ),
    "ELF validation checks architecture, dependency closure, ORIGIN rpaths and Noble ABI ceilings": (
        "DT_NEEDED" in SCRIPT and "GLIBCXX': (3, 4, 32)" in SCRIPT
        and "GLIBC': (2, 39)" in SCRIPT and "AArch64" in SCRIPT
        and "$ORIGIN" in SCRIPT and "rpath_dirs" in SCRIPT
    ),
    "Milestone 2 host LLVM builds X86/AArch64/AMDGPU with lld and installs device-libs": (
        "LLVM_TARGETS_TO_BUILD=\"X86;AArch64;AMDGPU\"" in SCRIPT
        and "stage_device_libs" in SCRIPT
        and "llvm-strip" in SCRIPT
    ),
    "device-libs CMake 4 policy patch is wired into fetch and device_libs stages": (
        "0003-device-libs-cmake4-cmp0053.patch" in SCRIPT
        and "CMP0053" in DEVICELIBS_PATCH
        and 'VERSION_LESS "4.0"' in DEVICELIBS_PATCH
    ),
    "Milestone 3 cross-builds target LLVM (AArch64;AMDGPU), comgr with host tools, and hipcc": (
        "stage_target_llvm" in SCRIPT
        and 'LLVM_TARGETS_TO_BUILD="AArch64;AMDGPU"' in SCRIPT
        and "LLVM_NATIVE_TOOL_DIR" in SCRIPT
        and "0004-comgr-cross-host-tools.patch" in SCRIPT
        and "COMGR_HOST_BC2H" in COMGR_PATCH
        and "COMGR_HOST_CLANG" in COMGR_PATCH
        and "stage_hipcc" in SCRIPT
    ),
    "Milestone 4 overlays GL/EGL/X11 dev headers, builds ARM64 compiler-rt builtins, and cross-builds clr/HIP": (
        "libgl-dev" in SCRIPT and "libegl-dev" in SCRIPT and "libx11-dev" in SCRIPT
        and "stage_compiler_rt" in SCRIPT
        and "libclang_rt.builtins-aarch64.a" in SCRIPT
        and "stage_hip" in SCRIPT
        and "HIPRTC_MC_TRIPLE=aarch64-linux-gnu" in SCRIPT
        and "0005-clr-cross-host-tools-and-hip-config.patch" in SCRIPT
        and "0006-hip-lang-config-cross-target.patch" in SCRIPT
        and "CMAKE_CXX_COMPILER_TARGET" in CLR_PATCH
        and "HIPRTC_MC_TRIPLE" in CLR_PATCH
        and "CMAKE_HIP_COMPILER_TARGET" in HIP_LANG_PATCH
    ),
    "target and host HIPCC frontends are built separately": (
        '"$BLD/hipcc"' in SCRIPT
        and 'CMAKE_TOOLCHAIN_FILE="$TOOLCHAIN_DIR/aarch64-noble-toolchain.cmake"' in SCRIPT
        and 'host_hipcc_build="$BLD/host-hipcc-system-clang"' in SCRIPT
        and 'host_clang=$(command -v clang)' in SCRIPT
        and 'host_clangxx=$(command -v clang++)' in SCRIPT
        and 'CMAKE_C_COMPILER="$host_clang"' in SCRIPT
        and 'CMAKE_CXX_COMPILER="$host_clangxx"' in SCRIPT
        and 'CMAKE_INSTALL_PREFIX="$HOST_ROCM"' in SCRIPT
        and 'HIP_CLANG_PATH="$HOST_LLVM/bin"' in SCRIPT
        and '[ -x "$HOST_ROCM/bin/hipcc" ]' in SCRIPT
        and "Machine:.*X86-64" in SCRIPT
    ),
    "host-native HIPCC probes system Clang against the host regex headers": (
        "host-hipcc-libstdcxx-probe.cpp" in SCRIPT
        and "#include <regex>" in SCRIPT
        and "std::regex_match(value, std::regex" in SCRIPT
        and '"$host_clangxx" -std=c++17 -fsyntax-only' in SCRIPT
        and "cannot parse the host libstdc++ regex headers" in SCRIPT
        and "host-hipcc-system-clang" in SCRIPT
    ),
    "HIP device compilation suppresses glibc SVE-only declarations through a build overlay": (
        "prepare_hip_glibc_compat_overlay() {" in SCRIPT
        and 'usr/include/aarch64-linux-gnu/bits/math-vector.h' in SCRIPT
        and '&& !defined(__HIP_DEVICE_COMPILE__)' in SCRIPT
        and 'source_header = Path(sys.argv[1])' in SCRIPT
        and 'overlay_header.write_text(updated)' in SCRIPT
        and 'source_header.write_text' not in SCRIPT
        and 'prepare_hip_glibc_compat_overlay "$hip_glibc_include_overlay"' in SCRIPT
        and '-I$hip_glibc_include_overlay' in SCRIPT
    ),
    "Fortran wrapper prioritizes Noble libraries for links and the smoke test uses that driver path": (
        "compile_only=0" in SCRIPT
        and 'for arg in "\\$@"; do' in SCRIPT
        and 'case "\\$arg" in' in SCRIPT
        and "-c|-S|-E) compile_only=1 ;;" in SCRIPT
        and 'if [ "\\$compile_only" -eq 1 ]; then' in SCRIPT
        and '-L"$SYSROOT/usr/lib/aarch64-linux-gnu"' in SCRIPT
        and '-L"$SYSROOT/lib/aarch64-linux-gnu"' in SCRIPT
        and '"$fortran_wrap" --sysroot="$SYSROOT" -fPIC -O3 -shared' in SCRIPT
        and "-fuse-ld=lld" in SCRIPT
        and 'local sysroot_lib="$SYSROOT/usr/lib/aarch64-linux-gnu"' in SCRIPT
        and "Shared library: [libc.so.6]" in SCRIPT
        and 'local lld="$HOST_LLVM/bin/lld"' not in SCRIPT
    ),
    "hipBLAS config uses an isolated cache and explicitly selects the Fortran wrapper": (
        'hipblas_build="$BLD/hipBLAS-noble-fortran"' in SCRIPT
        and 'cmake -S "$SRC/hipBLAS" -B "$hipblas_build" -G Ninja' in SCRIPT
        and '-DCMAKE_Fortran_COMPILER="$fortran_wrap"' in SCRIPT
        and 'cmake --build "$hipblas_build" --parallel "$JOBS"' in SCRIPT
        and 'cmake --install "$hipblas_build"' in SCRIPT
    ),
    "HIP smoke uses host HIPCC with target runtime paths and AArch64 compiler flags": (
        '"$HOST_ROCM/bin/hipcc" --offload-arch=gfx906' in SCRIPT
        and '"$TARGET_ROCM/bin/hipcc"' not in SCRIPT
        and 'HIP_PATH="$TARGET_ROCM"' in SCRIPT
        and 'HIP_ROCCLR_HOME="$TARGET_ROCM"' in SCRIPT
        and 'ROCM_PATH="$TARGET_ROCM"' in SCRIPT
        and 'HIP_CLANG_PATH="$HOST_LLVM/bin"' in SCRIPT
        and 'HIP_LIB_PATH="$TARGET_ROCM/lib"' in SCRIPT
        and 'DEVICE_LIB_PATH="$TARGET_ROCM/amdgcn/bitcode"' in SCRIPT
        and '--target=aarch64-linux-gnu --sysroot=$SYSROOT' in SCRIPT
        and '--gcc-install-dir=$gcc_dir' in SCRIPT
        and '--rocm-path=$TARGET_ROCM' in SCRIPT
        and '--hip-path=$TARGET_ROCM' in SCRIPT
        and '-I$TARGET_ROCM/include' in SCRIPT
        and '-stdlib=libstdc++' in SCRIPT
        and '-fuse-ld=lld' in SCRIPT
        and '-Wl,-rpath-link,$rpath_link' in SCRIPT
        and '"$REPO_ROOT/tests/hip-smoke.hip"' in SCRIPT
        and 'check_elf_tree "$smoke_bin"' in SCRIPT
    ),
    "patched CLR version-script and HIP graph forwarders are tested in the HIP stage": (
        'MI50_CLR_SOURCE="$SRC/clr" python3 "$REPO_ROOT/tests/test-rocm-arm64-cross-version-script.py"' in SCRIPT
    ),
    "QEMU accepts only HSA success, absent-KFD diagnostics, or verified unemulated KFD ioctl": (
        "Unable to open /dev/kfd read-write:" in SCRIPT
        and "ROCk module is NOT loaded" in SCRIPT
        and "0x80084b01" in SCRIPT
        and "errno=25" in SCRIPT
        and "Unexpected QEMU result" in SCRIPT
    ),
}


checks.update({
    "experimental HSA status values match the pinned ROCR 6.3.3 public ABI": all(
        token in HSA_SHIM
        for token in (
            "HSA_STATUS_ERROR_OUT_OF_RESOURCES       = 0x1008",
            "HSA_STATUS_ERROR_NOT_INITIALIZED        = 0x100B",
            "HSA_STATUS_ERROR_INVALID_ISA            = 0x100F",
            "HSA_STATUS_ERROR_INVALID_SYMBOL_NAME    = 0x1013",
            "static_assert(HSA_STATUS_ERROR_OUT_OF_RESOURCES == 0x1008)",
            "static_assert(HSA_STATUS_ERROR_INVALID_SYMBOL_NAME == 0x1013)",
        )
    ),
    "experimental HSA queue and AQL packet layouts are fixed-width and asserted": all(
        token in HSA_SHIM
        for token in (
            "typedef uint32_t hsa_queue_type32_t;",
            "HSA_QUEUE_TYPE_COOPERATIVE  = 2",
            "static_assert(sizeof(hsa_queue_type32_t) == 4);",
            "static_assert(sizeof(hsa_queue_t) == 40);",
            "static_assert(sizeof(hsa_kernel_dispatch_packet_t) == 64);",
            "static_assert(sizeof(hsa_barrier_packet_t) == 64);",
        )
    ),
    "experimental gfx906 kernel descriptor size and offsets are statically asserted": all(
        token in GFX_DISPATCH
        for token in (
            "static_assert(sizeof(amd_kernel_descriptor_t) == 64);",
            "static_assert(offsetof(amd_kernel_descriptor_t, kernarg_size) == 8);",
            "static_assert(offsetof(amd_kernel_descriptor_t, kernel_code_entry_byte_offset) == 16);",
            "static_assert(offsetof(amd_kernel_descriptor_t, kernel_code_properties) == 56);",
        )
    ),
    "TheRock builder refuses dirty or untracked source and never force-checks out": (
        'git -C "$SOURCE" status --porcelain --untracked-files=all' in THEROCK_BUILD
        and 'git -C "$SOURCE" checkout --detach FETCH_HEAD' in THEROCK_BUILD
        and "checkout --detach --force" not in THEROCK_BUILD
    ),
})

failed = []
for label, passed in checks.items():
    print(f"[{'PASS' if passed else 'FAIL'}] {label}")
    if not passed:
        failed.append(label)
if failed:
    raise SystemExit("Failed checks: " + "; ".join(failed))
