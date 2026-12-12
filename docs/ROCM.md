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

AMD's support matrix dropped gfx906 after 6.3, which is why the repo pins it,
but the *code* has not gone away: rocBLAS carries the same 130 gfx906 Tensile
logic files at `rocm-6.3.3`, `rocm-6.4.0` and `rocm-7.0.0`, and AMD's TheRock
build system still defines a `gfx906` target family (without hipBLASLt,
hipSPARSELt, Composable Kernel, rocWMMA and hipTensor). Debian sid's arm64
`librocblas4` 6.4.4 ships 140 gfx906 kernel files. So newer versions are an
option (`ROCM_VER=6.4.x`), just an untested one here. Current llama.cpp needs
ROCm 6.1 or newer. See [PYTORCH-ARM64.md](PYTORCH-ARM64.md) for prebuilt
arm64 ROCm packages.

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
