# Patch provenance and attribution

**Review date:** 2026-11-29  
**Scope:** Kernel, native ARM64, x86_64-to-AArch64 cross-build, and gfx906 workload patches in this repository.

This document records what the Git history establishes, what upstream code each patch modifies, and what has *not* been established about external origins. A patch being based on ROCm source does not mean the patch itself came from AMD or another upstream project.

## Important distinction: two different ROCm build paths

There are two different builds in this repository:

1. **Native AArch64 build — `scripts/build-rocm-aarch64.sh`.** This runs on an ARM64 machine, checks out the ROCm 6.3.3 component tags, and builds natively. The script explicitly says it applies no source patches. The cross-build patch series below is not a prerequisite for this path.
2. **Cross-build experiment — `scripts/build-rocm-arm64-cross.sh`.** This runs on an x86_64 host and attempts to create AArch64 host binaries with an AArch64 sysroot while using a host Clang that also has the AMDGPU backend. It applies local changes needed by that cross-build arrangement. It is a separate proof-of-concept path and must not be described as the tested or production native build.

The patch files are diffs against upstream component sources. They do not contain copied whole ROCm projects. For the software cross-build series, Git history attributes the additions to the repository's `HelaFaye` account. The patches do not contain upstream commit IDs or third-party patch URLs identifying another author's patch as their source. Our searches did not identify an exact matching public patch series; that is not proof that no related unpublished or unindexed work exists.

## Kernel patch

### `patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch`

**Purpose:** For amdgpu GTT buffer objects, select `ttm_write_combined` rather than `ttm_cached` when `dev_is_dma_coherent(adev->dev)` is false. This is intended for ARM64 hosts whose PCIe path does not snoop CPU caches, including the RK3588 scenario.

**Provenance and credit:**

- Introduced in [commit `76bf236`](https://github.com/HelaFaye/mi50-arm/commit/76bf23623f86f31d1686e37c9aa70f52acc044e0), “Add MI50-on-ARM64 guide, diagnostics, and build scripts”.
- GitHub records the commit author and committer as **`claude`**. The commit message explicitly credits **Claude Opus 5.5** as co-author and links its [Claude Code session](https://claude.ai/code/session_01C3b4bBBnrZp7hzqvS3ZaP7).
- The patch uses Linux DMA/TTM mechanisms (`dev_is_dma_coherent`, `ttm_write_combined`, and the TTM GTT mapping path). The repository history does not identify it as a cherry-pick or port of a particular upstream kernel commit or third-party patch.

**Validation status:** The project documentation records that the patch applies to Linux v6.12, v6.18, v7.3, and mainline, and compiles for arm64 against v6.12. It has **not** been validated on the actual Orange Pi 5 Plus + MI50 hardware. This is an experimental project patch, not an upstream Linux fix.

## x86_64-to-AArch64 ROCm cross-build patches

These patches were added in November 2026 as the cross-build script was developed in milestones. They are local adaptations against the ROCm 6.3.3 source tags, recorded in the following commits.

| Patch | Local purpose | Introducing commit / recorded author |
| --- | --- | --- |
| `0001-rocminfo-cross-system-processor.patch` | Use `CMAKE_SYSTEM_PROCESSOR` (target) rather than `CMAKE_HOST_SYSTEM_PROCESSOR` when deciding whether target-specific 64-bit compiler flags apply. | [`f1c5a5f`](https://github.com/HelaFaye/mi50-arm/commit/f1c5a5f1d94d02a01a00fdeab4eed6faa116ebda) — HelaFaye |
| `0002-rocr-runtime-aarch64-intrinsics.patch` | Replace x86-only pause/store-fence intrinsic call sites in ROCR with architecture-selected helpers; add AArch64 `yield` and `dsb st` implementations, retaining x86 intrinsics. | [`f1c5a5f`](https://github.com/HelaFaye/mi50-arm/commit/f1c5a5f1d94d02a01a00fdeab4eed6faa116ebda) — HelaFaye |
| `0003-device-libs-cmake4-cmp0053.patch` | Preserve the old CMake policy before 4.0, but use the supported NEW policy under CMake 4.0 and later. This is a CMake-version compatibility adjustment, not an ARM instruction patch. | [`4a56543`](https://github.com/HelaFaye/mi50-arm/commit/4a565438ca74522b05dd8998f09e98aee868ed06) — HelaFaye |
| `0004-comgr-cross-host-tools.patch` | Allow COMGR build-time utilities such as `bc2h` and the Clang used for PCH generation to be supplied as host-native tools rather than treating target-built tools as executable on the x86_64 build host. | [`9350abf`](https://github.com/HelaFaye/mi50-arm/commit/9350abfb5782cd9c595ce9e3e6325ccf5465f5b2) — HelaFaye |
| `0005-clr-cross-host-tools-and-hip-config.patch` | Pass the configured target triple to compiler-runtime discovery and the HIPRTC `llvm-mc` invocation in CLR's generated/build configuration. | [`e00f0d5`](https://github.com/HelaFaye/mi50-arm/commit/e00f0d56eddf9c2ba8fa47114cc4e3082ebf0b57) — HelaFaye |
| `0006-hip-lang-config-cross-target.patch` | Pass the HIP/C++ target triple when HIP language configuration queries the compiler for compiler-rt builtins. | [`e00f0d5`](https://github.com/HelaFaye/mi50-arm/commit/e00f0d56eddf9c2ba8fa47114cc4e3082ebf0b57) — HelaFaye |
| `0007-clr-aarch64-memory-barriers.patch` | Add architecture-specific barriers for the host-side sentinel/readback paths: AArch64 `dsb st` / `dsb sy`, and PowerPC `eieio` / `sync`, while retaining x86 fences. | [`e00f0d5`](https://github.com/HelaFaye/mi50-arm/commit/e00f0d56eddf9c2ba8fa47114cc4e3082ebf0b57) — HelaFaye |

The source code being changed comes from the ROCm 6.3.3 component repositories (including [rocminfo](https://github.com/ROCm/rocminfo/tree/rocm-6.3.3), [ROCR-Runtime](https://github.com/ROCm/ROCR-Runtime/tree/rocm-6.3.3), [llvm-project](https://github.com/ROCm/llvm-project/tree/rocm-6.3.3), [clr](https://github.com/ROCm/clr/tree/rocm-6.3.3), and [HIP](https://github.com/ROCm/HIP/tree/rocm-6.3.3)). These are **our downstream diffs against those sources**, not upstream patches authored by those repositories.

The AArch64 barrier instructions are based on the Arm architecture's instruction and memory-barrier model; the patch files do not cite a separate third-party implementation from which the changes were copied. Barrier selection is a correctness-sensitive change and remains subject to target-hardware validation. In particular, do not infer that an architecture mnemonic alone proves the required PCIe/device ordering for this board.

### HIP graph wrapper compatibility patches

- `0010-clr-hip-version-script-combined.patch` is an earlier combined attempt to adjust CLR's version-script symbol patterns.
- `0011-clr-hip-graph-api-forwarders.patch` is the replacement used by the cross-build script. It adds forwarding definitions in `hip_table_interface.cpp` for graph APIs and adjusts the version script to match C++-mangled names.

These are **not ARM64-specific instruction patches**. They address a source/API forwarding and symbol-export gap encountered in the cross-build path. The script's `apply_clr_hip_graph_api_patch()` helper reverses the legacy `0010` patch if present and applies `0011`. Treat `0010` as superseded; do not apply both as a cumulative series.

For context, ROCm 6.3.3's CLR source already declares/exports several of these graph API names in its version script, while the forwarding layer in `hip_table_interface.cpp` was incomplete. A later upstream change, [ROCm/rocm-systems commit `666d066`](https://github.com/ROCm/rocm-systems/commit/666d066f964d9a206ce0080ac155de0a1a285a90) / [PR #15085](https://github.com/ROCm/rocm-systems/pull/15085), fixes missing runtime dispatch-table entries for the eight external-semaphore graph APIs in newer upstream code. That upstream change is related API history, **not the source of our patch**: it changes dispatch-table initialization and argument validation, whereas our 6.3.3 downstream patch adds the wrapper forwarders and symbol-map adjustments.

## Other gfx906 patch: not an ARM64 patch

`patches/0001-bitsandbytes-disable-hipblaslt-gfx906.patch` is a separate gfx906 workload compatibility patch. It adds a bitsandbytes build option to avoid HIPBLASLt, whose gfx906 device-library payload is unavailable in the configurations documented by this project. It is not used by the ROCm ARM64 native or cross-build scripts and should not be grouped with the ARM64 port patches.

Its changes were introduced and subsequently corrected in [commit `552d9b7`](https://github.com/HelaFaye/mi50-arm/commit/552d9b79b8b0db428a2cef4f6b7a1d309b0b9f6d) and [commit `fd0a2ae`](https://github.com/HelaFaye/mi50-arm/commit/fd0a2ae7c63d65a5c7daf5a5466d83d931d35f0f), both recorded under HelaFaye.

## Related upstream and community work — credited, but not patch origins

The following work provides relevant upstream groundwork or a useful gfx906 reference. We found no evidence that our ARM64 patch series was copied from these projects.

- **AMD ROCm / TheRock maintainers and contributors.** Our TheRock experiment consumes upstream TheRock and ROCm components; all compiler/runtime/library implementation ownership remains with those upstream projects. Relevant gfx-family history includes [TheRock PR #3564](https://github.com/ROCm/TheRock/pull/3564) (Luc Bruni / `lucbruni-amd`, gfx900-family enablement), [PR #5715](https://github.com/ROCm/TheRock/pull/5715) (Brad Pepers / `BradPepersAMD`, rocWMMA build-fix context for gfx900/gfx906/gfx101X), and [PR #8523](https://github.com/ROCm/TheRock/pull/8523) (Sa Faizal / `sa-faizal`, updating GPU support from published tarballs). These are upstream target/build-system contributions, not AArch64 port patches used by this repository.
- **mixa3607 — [ML-gfx906](https://github.com/mixa3607/ML-gfx906).** At the time of this review the repository showed roughly 395 stars and 42 forks and published TheRock-based gfx906 packages/images for Radeon VII / MI50 / MI60. Its documentation shows Ubuntu 24.04 package/image workflows for TheRock 7.14, 10.0, and 10.1. We did not find an explicit ARM64 build-host claim in its build documentation, so it is a strong gfx906/TheRock reference but **not evidence of an ARM64 TheRock host build** and not the source of our cross patches.
- **Linux kernel DMA/TTM and Arm architecture documentation.** The kernel patch is expressed in terms of existing Linux DMA coherency and TTM memory-caching APIs; the AArch64 barrier additions use architectural instructions. Those standards and upstream APIs are the technical basis, not a claim that a specific external patch was copied.

## Attribution limits

Git metadata identifies the account that authored and committed the software cross-build patch additions as HelaFaye, and separately identifies Claude / Claude Opus 5.5 for the original kernel patch. Git metadata does not record every tool, reviewer, or design conversation used while developing the diffs. We therefore credit only the authorship that is actually recorded, and do not invent co-authors or attribute these changes to AMD.

The patch series has not been accepted upstream. It should be treated as downstream experimental work until each patch is reviewed against the current component sources, the cross-build is reproducible, and the runtime is validated on the intended system.
