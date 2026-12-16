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

## Experimental x86_64-to-AArch64 rocBLAS/hipBLAS cross-build

The separate `scripts/build-rocm-arm64-cross.sh` path cross-builds ROCm 6.3.3
for an Ubuntu Noble AArch64 sysroot from an x86-64 host. Its five experimental
BLAS stages are `blas_fetch`, `msgpack`, `hipblas_common`, `rocblas`, and
`hipblas`. This is not the native ARM64 build and does not qualify a physical
MI50 runtime.

### Completed cross-build evidence — 2026-12-15

A full `run-mi50-resolute-image-local.sh rocm` run from clean source commit
`05128d80d8967e26476ce21b70e8893e807d5675` (x86-64 Arch host, Clang/LLD
23.1.7, ShellCheck 0.12.0) completed all five BLAS stages and `verify`, and
wrote a v2 prefix manifest (`ROCM_VER=6.3.3`,
`PREFIX_INPUTS_SHA=bc2aaf19257225b5b8d20c038a8f5ee114475ff3d1ced886e23c85ff667eedb7`,
`ARMBIAN_REF=db15c9ea657a9723dfb62d0c862d17a33987d12a`).

| Output | Result |
| --- | --- |
| `lib/librocblas.so.4.3` | ELF64 AArch64; SHA-256 `dd7c99805c1391e4ca694dc70aa68ad4e85721bc04a8716133017c4b31c61327`; RUNPATH `/opt/rocm/lib:$ORIGIN/../lib:$ORIGIN/../lib/rocblas/lib` |
| `lib/libhipblas.so.2.3` | ELF64 AArch64; SHA-256 `f1584ecda693d735ac7bc48f3ba8f88bae0e7dc6a48ba745337030dc92f0ea29`; RUNPATH `/opt/rocm/lib:$ORIGIN/../lib:$ORIGIN/../lib/hipblas/lib`; needs `librocblas.so.4` and `libamdhip64.so.6` |
| `lib/rocblas/library` | 211 files (129 MB): 71 `.hsaco`, 42 `.co`, 97 `.dat`, 1 `.txt`; 156 filenames carry `gfx906` |
| `verify` ELF audit | 113 AMDGPU code objects, all `EF_AMDGPU_MACH` gfx906 (0x02f); 101 installed host ELF objects (112 with dependencies) passed AArch64, dependency-closure and Noble symbol-version ceilings (GLIBC ≤ 2.39, GLIBCXX ≤ 3.4.32, CXXABI ≤ 1.3.14) |
| HIP smoke / QEMU | HIP smoke executable passed the ELF audit; QEMU `rocminfo` reached HSA/libhsakmt KFD init (`AMDKFD_IOC_GET_VERSION` is not emulated by qemu-user) |

These measurements document the 2026-12-15 build at the stated commit; they are
not evidence that a later source revision was rebuilt. The source-pin hardening
in the current PR changes `build-rocm-arm64-cross.sh`, which is part of the
prefix input digest. It therefore invalidates reuse of the earlier prefix
manifest for the updated source: rerun `rocm` mode from the current clean head
before treating the output as the current branch's build result.

### Source integrity and Resolute image ABI gate

The BLAS fetch and consuming stages lock rocBLAS, Tensile, hipBLAS-common,
hipBLAS, and msgpack-c to reviewed commit IDs. They reject both modified
tracked files and untracked files before building, and recheck the source pins
when resumed at a later stage. rocBLAS's `tensile_tag.txt` must also match the
locked Tensile commit.

The image verifier mounts the generated image read-only and checks the staged
ROCm dependency closure against the actual Resolute rootfs. The checker follows
`DT_NEEDED`, `RPATH`/`RUNPATH`, and in-root symlinks, then compares each
consumer's GNU version requirements with the version definitions exported by
the exact resolved library in that rootfs. A synthetic fixture covers both a
matching provider and a same-SONAME provider missing a required version.

**Still required before this PR leaves draft:** rerun the full cross-build from
the source-hardened head, then run image verification against the resulting
Resolute image and retain its log/report. The fixture proves the checker's
logic, not the compatibility of an uninspected image. No physical Orange Pi 5
Plus / MI50 execution of rocBLAS or hipBLAS is claimed.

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
