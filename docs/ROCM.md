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

The native build checks out the ROCm 6.3.3 source tags and builds on
the AArch64 machine itself. It does **not** apply the cross-build patch series.
The build script does handle three packaging/layout details that a plain
source install does not provide in the expected locations (found while
bringing up the build):

- compiler-rt builtins, which `hip::host` links;
- the `lib/llvm` path, where hipcc looks for clang;
- the `amdclang`/`amdclang++` names, which Tensile looks for.

### Separate x86_64-to-AArch64 cross-build experiment

`scripts/build-rocm-arm64-cross.sh` is a different, experimental path. It
runs on x86_64 and attempts to produce AArch64 host binaries using an ARM64
sysroot and host-native build tools. It applies local downstream changes in
`patches/0001-rocminfo-*` through `patches/0007-*` and
`patches/0011-*`. These address target-vs-host processor selection,
AArch64 runtime intrinsics/barriers, CMake 4 policy compatibility, host
build-tool selection, and target-triple propagation. The older
`patches/0010-*` is superseded by `0011-*`.

Those changes are for the **cross-build experiment**, not requirements of
`scripts/build-rocm-aarch64.sh`. The cross path has not been demonstrated to
produce a complete, hardware-validated ROCm stack on the target system.
Its `stage_hip` now runs the version-script/dispatch-forwarder regression
test against the patched CLR checkout. Its final verification builds a separate host-native HIPCC frontend
under `$HOST_ROCM`. That driver uses `HIP_CLANG_PATH=$HOST_LLVM/bin` for
host-runnable Clang, while `HIP_PATH`, `HIP_ROCCLR_HOME`, `HIP_LIB_PATH`,
and `DEVICE_LIB_PATH` point at the AArch64 target ROCm prefix. Explicit
AArch64 target, sysroot, GCC runtime, ROCm/HIP installation paths, target HIP headers, linker, rpath, and rpath-link flags are
passed to compile and link `tests/hip-smoke.hip` for gfx906. The resulting
binary is checked as AArch64 and its dependencies are validated against the
Noble sysroot/target prefix. The AArch64 target `hipcc` is never executed on
the x86_64 builder. The smoke executable is **not run** by the cross-build:
it still requires a suitable ARM64 host and physical MI50 for runtime testing.
See [PATCH-PROVENANCE.md](PATCH-PROVENANCE.md) for patch-by-patch purpose,
introducing commits, credits, related upstream work, and validation limits.

## Why we retain 6.3.3

ROCm 6.3.3 is the legacy source-build baseline selected by this project.
An important correction to earlier wording: AMD's versioned
[ROCm 6.3.3 Linux installation guide](https://rocm.docs.amd.com/_/downloads/install-on-linux/en/docs-6.3.3/pdf/)
§9.1 explicitly lists **AMD Instinct MI50 — GCN5.1 — gfx906** in its
supported-GPU table. The guide also lists Radeon VII family products as gfx906.
We should not describe the MI50 GPU itself as unsupported by ROCm 6.3.3.

That GPU-level listing does **not** qualify our complete host platform.
AMD's 6.3.3 operating-system table lists specific supported OS and kernel
combinations; it does not qualify an AArch64 RK3588 host running
Armbian/Ubuntu 26.04 with our host-side kernel configuration and PCIe
coherency adaptations. **GPU support and host-platform support are separate
questions.** Our build scripts and patches do not make the board/OS/kernel
combination an AMD-validated platform.

AMD's [ROCm 6.3.3 release notes](https://rocm.docs.amd.com/en/docs-6.3.3/about/release-notes.html)
say operating-system and hardware support were unchanged from 6.3.2. The
[compatibility matrix](https://rocm.docs.amd.com/en/docs-6.3.3/compatibility/compatibility-matrix.html)
is a useful summary, but its condensed GPU-target table omits gfx906; do not
use that summary to override the explicit MI50/gfx906 entry in the versioned
Linux installation guide. Component-version lists also do not guarantee
that every library contains every gfx906 kernel. Validate each required
library against its actual build output and runtime behaviour, especially
rocBLAS/Tensile and optional libraries such as hipBLASLt.

AMD's 6.3.3 Linux installation guide §10.5 documents a multi-GPU application
hanging while GPU usage stays at 100% without the expected temperature rise.
It recommends checking for `iommu=pt` on the kernel command line and links
to [RCCL issue #1129](https://github.com/ROCm/rccl/issues/1129). A
[July 2025 TheRock issue #9141](https://github.com/ROCm/TheRock/issues/9141)
reports a four-MI50 system running ROCm 6.3.3 with GPU utilization stuck at
100% while multiple models are loaded. These reports are not proven to share
a root cause, but AMD's own note makes the IOMMU setting a useful diagnostic
lead.

## Community gfx906 artifacts after ROCm 6.3.3

The production build remains pinned to ROCm 6.3.3. There is community evidence
that individual gfx906 rocBLAS/Tensile assets appeared in later package sets,
but this must not be confused with official MI50 support.

The MI50-specific community guide
[`nullkalahar/mi50-rocm7`](https://github.com/nullkalahar/mi50-rocm7)
publishes approximately 156 gfx906-named rocBLAS/Tensile files and describes
them as extracted from a ROCm 6.4-era rocBLAS package. Its guide also says a
direct ROCm 6.4.0 installation contains the relevant files, while ROCm 7.0+
packages need them restored manually. It reports using the files with ROCm
7.0.2. This is a community packaging recipe, not an AMD validation report;
the repository does not declare a license, so we link to it but do not copy
its scripts or kernel binaries.

AMD's official
[ROCm 6.4.0 Linux system requirements](https://rocm.docs.amd.com/projects/install-on-linux/en/docs-6.4.0/reference/system-requirements.html)
explicitly mark MI50/gfx906 as **not officially supported**. Finding gfx906
Tensile files in a 6.4-era package therefore does not mean AMD qualified the
MI50 on ROCm 6.4, or that every component contains gfx906 kernels. Conversely,
a component's missing precompiled kernels do not prove every ROCm 6.4 build
lacks all gfx906 code. Validate the actual libraries and workloads needed.

A related project,
[`daimonionnn/amd-vega-rocm-vulkan-llm-toolkit`](https://github.com/daimonionnn/amd-vega-rocm-vulkan-llm-toolkit),
reports ROCm 6.3.4 gfx900 findings for Vega 8 / Vega 10. Those gfx900 results
are not direct evidence for gfx906 / MI50 and are not the source for this
repository's MI50 kernel-availability claims.

## TheRock experiment

We maintain a separate, non-production [TheRock ARM64/gfx906 experiment](../experiments/therock/README.md).
It pins TheRock 10.3.0 and uses TheRock's own source-fetch, CMake, artifact,
and provenance tooling. It is an integration/build harness around upstream
software, not a second ROCm implementation. The public upstream history we
reviewed shows an early 6.3.1 baseline and then 6.4.0/6.5.0/7.0.0; we found
no public TheRock 6.3.3 release or MI50 validation record. Details and source
links are in the experiment notes.

The experimental stack must not replace this 6.3.3 baseline until the native
ARM64 build, Resolute ABI checks, and physical MI50 validation gates pass.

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
| Multi-GPU workload hangs while GPU usage stays at 100% without the expected temperature increase | AMD's ROCm 6.3.3 Linux guide §10.5 recommends checking `iommu=pt` in `/proc/cmdline`; see [RCCL issue #1129](https://github.com/ROCm/rccl/issues/1129). This is a diagnostic lead, not a confirmed explanation for every such hang. |
| `hipcc`: `/opt/rocm/lib/llvm/bin/clang++: not found` | Rerun the `llvm` stage, which creates the `lib/llvm` link |
| `hip-smoke` prints `FAIL: h[...]` or hangs | Check that `HSA_USERPTR_FOR_PAGED_MEM=0` is set and that the kernel patch is applied, then try `HSA_DISABLE_CACHE=1` and `HSA_ENABLE_SDMA=0` |
| rocBLAS: `Cannot read TensileLibrary.dat ... for GPU arch : gfx906` | rocBLAS was built without gfx906. Rerun the `rocblas` stage |
| Tensile: `No assembler available` | Rerun the `llvm` stage, which creates the `amdclang++` link |
| Tensile stage runs out of memory | Lower `JOBS` (it's passed as `Tensile_CPU_THREADS`) |
| `Memory access fault by GPU` | Run with `AMD_LOG_LEVEL=3` and capture `dmesg`. This is usually coherency or the BAR, not ROCm |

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
