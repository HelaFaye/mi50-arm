# ROCm on aarch64 for gfx906

AMD publishes no aarch64 ROCm packages, so you have to build it.
`scripts/build-rocm-aarch64.sh` builds the minimum llama.cpp needs, at tag
`rocm-6.3.3`, for gfx906 only, into `/opt/rocm`:

| Stage | Source | Provides |
| --- | --- | --- |
| `rocm_cmake` | ROCm/rocm-cmake | CMake helpers |
| `llvm` | ROCm/llvm-project | clang, lld, compiler-rt builtins, the AMDGPU backend (`/opt/rocm/llvm`, also linked as `/opt/rocm/lib/llvm`) |
| `device_libs`, `comgr`, `hipcc` | ROCm/llvm-project `amd/*` | device bitcode libraries, code-object manager, hipcc |
| `rocr` | ROCm/ROCR-Runtime | `libhsa-runtime64`, `libhsakmt` (ROCT was merged into ROCR in 6.3) |
| `rocminfo` | ROCm/rocminfo | `rocminfo`, `rocm_agent_enumerator` |
| `hip` | ROCm/clr + ROCm/HIP | `libamdhip64`, HIP headers |
| `hipblas_common`, `rocblas`, `hipblas` | ROCm/* | BLAS for llama.cpp |

ROCm 6.3.3 is *not* quite portable: ROCR-Runtime and CLR call the x86
intrinsics `_mm_pause`, `_mm_sfence` and `_mm_mfence` without an architecture
guard, so they don't compile on aarch64 as-is. The script applies
`patches/0002-rocr-runtime-aarch64-intrinsics.patch` and
`patches/0007-clr-aarch64-memory-barriers.patch` (`yield`, `dsb st`, `dsb sy`)
plus the CMake 4 guard `0003`. An earlier version of this page said no patches
were needed; that was only ever tested on x86. The GPU code itself comes from
LLVM's AMDGPU backend whatever the host architecture.

The script also fixes up three things a plain source build lacks compared to
AMD's packages (each one was found by running the build):

- compiler-rt builtins, which `hip::host` links;
- the `lib/llvm` path, where hipcc looks for clang;
- the `amdclang`/`amdclang++` names, which Tensile looks for.

## Why 6.3.3

ROCm 6.3.3 is retained as the project's legacy source-build baseline, not as a
claim that the MI50 remains fully supported. AMD's ROCm 6.3.2 Linux system
requirements mark Instinct MI50 / GCN 5.1 / gfx906 as **deprecated**; the ROCm
6.3.3 release notes say its operating-system and hardware support are unchanged
from 6.3.2. AMD's ROCm 6.4.0 Linux requirements then mark MI50 / gfx906 as
**not officially supported**. See the versioned
[6.3.2 system requirements](https://rocm.docs.amd.com/projects/install-on-linux/en/docs-6.3.2/reference/system-requirements.html),
[6.3.3 release notes](https://rocm.docs.amd.com/en/docs-6.3.3/about/release-notes.html),
and [6.4.0 system requirements](https://rocm.docs.amd.com/projects/install-on-linux/en/docs-6.4.0/reference/system-requirements.html).

The 6.3.3 Linux installation guide includes the MI50/gfx906 row, but its GPU
entry must be read together with the deprecation state inherited from 6.3.2.
This is not a full-support claim. Nor does GPU-level support qualify the
Orange Pi 5 Plus / RK3588 ARM64 host, Armbian kernel, PCIe topology, or our
non-coherent GTT workaround; those are outside AMD's validated host platform
matrix. Each required component must still be checked for actual gfx906 kernels
and runtime behavior. In particular, do not infer that every rocBLAS/Tensile or
optional library build contains every gfx906 kernel.

## Resources

Measured during a full build on a 4-core x86 machine ([TESTING.md](../TESTING.md)):

- **Disk:** about 12 GB in total: 8.9 GB of sources and build trees (which you
  can delete afterwards) plus 3.3 GB installed in `/opt/rocm`. Put `SRC` on
  NVMe or USB SSD storage, not the SD card.
- **RAM:** LLVM linking is the peak. On a 16 GB board use `JOBS=6 LINK_JOBS=1`
  and add 8 GB of swap. On 8 GB, use `JOBS=3` plus swap.
- **Time:** LLVM took about 1.5 h on 4 x86 cores. Expect 2–4 h on RK3588's 4+4
  cores, plus rocBLAS/Tensile.

You can also build on any bigger aarch64 machine (a cloud Graviton or Ampere
instance works) and copy `/opt/rocm` over as a tarball. The build is
self-contained in `ROCM_PATH`.

To resume after a failure, fix the problem and rerun from the failed stage:
`./scripts/build-rocm-aarch64.sh rocblas`. Rerunning from an earlier stage is
cheap, because everything after it rebuilds incrementally.

## Verify

```bash
. scripts/rocm-env.sh
rocminfo | grep -E 'Name:.*gfx906|Marketing'
hipcc --offload-arch=gfx906 tests/hip-smoke.hip -o /tmp/hip-smoke && /tmp/hip-smoke
# expected on a working MI50 (exact name/size vary):
# device 0: AMD Instinct MI50 ... (gfx906:...), ~32 GiB
# PASS: 1048576 values round-tripped through the GPU
```

`hip-smoke` checks every HIP call and verifies 1 Mi values, so a coherency
problem shows up as a `FAIL: h[...]` mismatch rather than as silent garbage.

## Coherency settings (RK3588 and other non-coherent hosts)

`scripts/rocm-env.sh` sets `HSA_USERPTR_FOR_PAGED_MEM=0`. Without it,
libhsakmt puts ROCm's queues, signals and host allocations in cached user
pages the GPU can't see coherently. The kernel patch alone can't fix that.
Details are in [KERNEL.md](KERNEL.md#rocm-needs-one-more-setting).

## Troubleshooting

| Symptom | Try |
| --- | --- |
| `ROCk module is NOT loaded, possibly no GPU devices` (rocminfo) or `no ROCm-capable device is detected` (HIP) | `/dev/kfd` is missing (`CONFIG_HSA_AMD`), or your user isn't in the `render` and `video` groups |
| `rocminfo` exits but does not show the MI50 | Run `sudo ./scripts/check-mi50.sh`: it reports the command exit status and retains error output. `lspci` confirms PCI enumeration only; verify amdgpu binding, `/dev/kfd`, render nodes, KFD topology and kernel logs separately |
| `hipcc`: `/opt/rocm/lib/llvm/bin/clang++: not found` | Rerun the `llvm` stage, which creates the `lib/llvm` link |
| `hip-smoke` prints `FAIL: h[...]` or hangs | Check that `HSA_USERPTR_FOR_PAGED_MEM=0` is set and that the kernel patch is applied, then try `HSA_DISABLE_CACHE=1` and `HSA_ENABLE_SDMA=0` |
| rocBLAS: `Cannot read TensileLibrary.dat ... for GPU arch : gfx906` | rocBLAS was built without gfx906. Rerun the `rocblas` stage |
| Tensile: `No assembler available` | Rerun the `llvm` stage, which creates the `amdclang++` link |
| Tensile stage runs out of memory | Lower `JOBS` (it's passed as `Tensile_CPU_THREADS`) |
| `Memory access fault by GPU` | Run with `AMD_LOG_LEVEL=3` and capture `dmesg`. This is usually coherency or the BAR, not ROCm |

When diagnosing discovery, do not pipe `rocminfo` directly into `grep`: that can discard its error text and hide the program's exit status. The read-only `scripts/check-mi50.sh` probe now runs it with `HSA_USERPTR_FOR_PAGED_MEM=0`, reports its exit status, and prints the full diagnostic output on failure. A successful probe must report a GPU agent named `gfx906`; PCI visibility in `lspci` alone is not GPU runtime qualification.

## Experimental rocBLAS/hipBLAS ARM64 cross-build validation

The earlier experimental branch
[`feat/cross-rocblas-hipblas`](https://github.com/HelaFaye/mi50-arm/tree/feat/cross-rocblas-hipblas)
was five commits ahead and forty-one behind production `main`. Its five
cross-BLAS stages have been ported, without merging the stale branch history,
to the isolated validation branch
[`work/rocblas-hipblas-cross-validation`](https://github.com/HelaFaye/mi50-arm/tree/work/rocblas-hipblas-cross-validation),
created from MI50 `main` at `6ed2dbd`.

The port adds exact source commit checks for:

| Component | Release/tag | Commit |
| --- | --- | --- |
| rocBLAS | `rocm-6.3.3` | `8ebd6c11c40b7cd785c78d8d5a032e37dc913924` |
| Tensile | rocBLAS `tensile_tag.txt` | `aca95d1743c243dd0dd0c8b924608bc915ce1ae7` |
| hipBLAS-common | `rocm-6.3.3` | `c0815cfbff6aa29d2640a624db5175c36e00b046` |
| hipBLAS | `rocm-6.3.3` | `e75831fa5e92638c8473bd01aea65a3df181d041` |
| msgpack-c | `cpp-6.1.0` | `8c602e8579c7e7d65d6f9c6703c9699db3fb0488` |

Tensile's commit is checked both against its upstream release ref and the
exact commit required by rocBLAS. The msgpack-c tag is also checked against
its resolved commit. The cross-toolchain keeps host-runnable LLVM/Tensile
tools separate from the AArch64 sysroot and target ROCm prefix, and limits
generated device kernels to `gfx906`.

The ROCm 6.3.3 hipBLAS CMake project enables the Fortran language even when
`BUILD_WITH_SOLVER=OFF`. The cross-build therefore requires an
AArch64-targeting GNU Fortran compiler (default:
`aarch64-linux-gnu-gfortran`, configurable with `FORTRAN_COMPILER`). The
script checks its target triple, wraps it with the Noble sysroot, and sets
`CMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY` for BLAS CMake
configuration so cross-compiler probes do not try to link host executables.

The default build sequence now includes `blas_fetch`, `msgpack`,
`hipblas_common`, `rocblas`, `hipblas`, and `blas_verify`. The BLAS
verification stage requires both `librocblas.so` and `libhipblas.so` to be
AArch64, requires a gfx906-named Tensile library entry, and inspects the
Tensile directory for AMDGPU ELF code objects whose ISA note or name identifies
gfx906. The general ELF audit distinguishes AMDGPU code objects from AArch64
host libraries rather than incorrectly applying host ABI checks to GPU
binaries. The subsequent `verify` stage checks the full installed target
prefix, recursive `DT_NEEDED` dependency closure, build-host path leakage,
and Noble `GLIBC`/`GLIBCXX`/`CXXABI` symbol-version ceilings.

The regression suite
[`tests/test-rocm-arm64-cross-blas.py`](../tests/test-rocm-arm64-cross-blas.py)
is wired into the existing `.github/workflows/ci.yml` cross-build regression
step. It tests source pins, stage ordering and dispatch, the host/target
toolchain split, AArch64 Fortran setup, gfx906 CMake options, and the artifact
verification gates. CI also executes the actual `blas_fetch` and `msgpack`
stages on a clean hosted x86-64 runner, verifying the upstream source pins and
installing the header-only msgpack dependency. This does not execute the
large rocBLAS/Tensile or hipBLAS cross-build.

## Recorded cross-build and image evidence — 2026-12-16/17

A full x86_64-to-AArch64 cross-BLAS build on 2026-12-15 from source commit
`05128d80d8967e26476ce21b70e8893e807d5675` completed the five BLAS stages
and the final verify stage. It produced AArch64 `librocblas.so.4.3` and
`libhipblas.so.2.3`; the Tensile library contained 211 files (129 MB), with
113 AMDGPU code objects identified as gfx906. The installed host ELF closure
passed the Noble dependency and symbol-version ceilings. The build's library
hashes and full evidence are recorded in the maintainer build report.

On 2026-12-16, a Resolute Orange Pi 5 Plus image generated from MI50 source
commit `c8b41948f7bcdec9daa4185610da60b3ea7b95c2` passed the read-only
audit against its actual mounted rootfs: 225 ELF objects, 723 dependency
edges, and 2,444 GNU symbol-version requirements resolved; all `/opt/rocm`
symlinks were contained and resolvable; the installed AMDGPU module was
present; and the GPT, root partition and Armbian checksum checks passed.
The raw image SHA-256 was
`fc3e526661dedcc217cdf988cd7785d409227adea62d662dbd1ddaa44e696d76`;
the Zstandard image SHA-256 was
`d577cde563bb6a0317e395d94e3ab07694258bd74f6b9ab4cfd6d0c23e7776ac`.
The artifact remains alpha / hardware untested.

The ARM64 QEMU discovery test passed 17/17 in
[CI run 49961465880](https://github.com/HelaFaye/mi50-arm/actions/runs/49961465880).
It runs the diagnostic with synthetic sysfs and mocked PCI, dmesg and ROCm
tools inside an ARM64 userspace container under QEMU user-mode emulation.
It does not boot the Resolute image or emulate the RK3588 PCIe controller.
Physical Orange Pi boot, MI50 enumeration, BAR allocation, AMDGPU/KFD
initialization and HIP execution remain hardware-only qualification gates.

## llama.cpp tips for the MI50

- Fully offload with `-ngl 99`. Partial offload over Gen3 x4 is slow.
- `-fa on` (flash attention) works on gfx906 with both backends and saves VRAM
  at long context lengths.
- For one-shot prompts, use `llama-completion`; `llama-cli` is now
  conversation-first. `llama-server` provides an OpenAI-compatible API.
- Compare the backends with `llama-bench`. On gfx906, Vulkan often matches
  HIP for token generation, while HIP is usually faster at prompt processing.
- To check a backend without the MI50 (CI, or a machine with no GPU):
  `GGML_VK_VISIBLE_DEVICES=0` lets llama.cpp use Mesa's software Vulkan
  device (lavapipe), which it otherwise hides.


## Separate experimental x86_64-to-AArch64 cross-build

`scripts/build-rocm-arm64-cross.sh` is separate from the native ARM64 build
above. It uses an Ubuntu Noble 24.04 target sysroot and downstream patches to
cross-build the core runtime and HIP host components from an x86_64 builder.
It is a build/ABI experiment, not an officially supported AMD build path and
not evidence that this host platform or a physical MI50 has been validated.

The cross-build's HIP stage runs the version-script and dispatch-forwarder
regression test against the patched CLR source.

Its final verification builds a separate host-native HIPCC frontend under
`$HOST_ROCM`. The driver uses `HIP_CLANG_PATH=$HOST_LLVM/bin` for
host-runnable Clang, while `HIP_PATH`, `HIP_ROCCLR_HOME`, `HIP_LIB_PATH`,
and `DEVICE_LIB_PATH` point at the AArch64 target ROCm prefix. Explicit
AArch64 target, sysroot, GCC runtime, ROCm/HIP installation paths, target HIP headers, linker, rpath, and rpath-link flags are
passed to compile and link `tests/hip-smoke.hip` for gfx906. A build-only include overlay guards glibc's AArch64 SVE vector declarations with `!defined(__HIP_DEVICE_COMPILE__)`, avoiding host SVE type declarations during the AMDGPU device pass while leaving the sysroot and final image headers untouched. The resulting
binary is checked as AArch64 and its dependencies are validated against the
Noble sysroot/target prefix. The AArch64 target `hipcc` is never executed on
the x86_64 builder. The smoke executable is not run by the cross-build;
running it still requires an ARM64 host with the MI50 installed.

The Resolute image workflow has a separate post-packaging dependency check:
it verifies the staged ROCm ELF objects' direct and transitive `DT_NEEDED`
dependencies against the actual Ubuntu Resolute 26.04 rootfs. See
[MI50-IMAGE-CI.md](MI50-IMAGE-CI.md) for the image validation boundary.


For physical MI50 inventory, `check-mi50.sh` unsets
`HSA_OVERRIDE_GFX_VERSION`; do not use a compatibility override to identify
the card. The diagnostic associates `Name: gfx906` with `Device Type: GPU`
inside the same rocminfo agent block, avoiding a false positive when separate
CPU and GPU agents contain those strings.


## Experimental native ARM64 TheRock build

The separate [TheRock ARM64/gfx906 experiment](../experiments/therock/README.md)
pins ROCm/TheRock 10.3.0 at the exact commit in
[`experiments/therock/lock.json`](../experiments/therock/lock.json). Its source
audit inspects upstream gfx906 metadata, exclusions, CI scheduling, and the
minimal artifact dependency chain. The manual native build targets only the
declared core compiler/runtime/HIP components and writes beneath a dedicated
builder root; it does not replace `/opt/rocm`, the ROCm 6.3.3 scripts, or the
Resolute image prefix.

The build requires native AArch64 Ubuntu 24.04 and at least 240 GiB free on a
dedicated persistent filesystem, plus the pinned patched `patchelf`. The
expensive workflow is manual-only and its native build job uses a dedicated
self-hosted runner. A source audit is not a build; a successful native build
is not proof of Resolute ABI compatibility or MI50 runtime support. Migration
requires a dependency/ELF audit against the Ubuntu 26.04 image, separate-prefix
packaging, and physical Orange Pi 5 Plus + MI50 validation. Until those gates
pass, production remains on the existing ROCm 6.3.3 baseline.
