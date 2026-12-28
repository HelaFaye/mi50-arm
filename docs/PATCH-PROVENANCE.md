# Patch provenance and attribution

**Review date:** 2026-12-17  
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

**Closely related earlier implementation:** On 22 October 2026, **Joshua Warren** (`joshuaswarren`) committed a similar check in the
[`aurora-silicon/linux` kernel fork](https://github.com/aurora-silicon/linux):
[commit `ad99d32`](https://github.com/aurora-silicon/linux/commit/ad99d32f4da8ea84119bd1d96260ffb70389b4f4),
also carried in [commit `3306be2`](https://github.com/aurora-silicon/linux/commit/3306be2c1003e7537547a836825c9d66a91951f7).
That code chooses `ttm_write_combined` when the device is non-DMA-coherent
**and** PCI BAR0 has `IORESOURCE_MEM_NONPOSTED`, addressing Apple Silicon PCIe
tunnels. At review time the fork showed approximately 108 stars and 95 forks.

The shared mechanism is unusually close: both changes inspect
`dev_is_dma_coherent()` and change the GTT caching mode to
`ttm_write_combined`. The conditions are not identical. Warren's change is
restricted to non-coherent devices behind a non-posted BAR; our patch uses
`!dev_is_dma_coherent(adev->dev)` without the BAR flag condition and targets
RK3588. Our introducing commit does not reference Warren's commits, and we
cannot establish whether the earlier work informed the local patch. We credit
Warren's code as **preceding related prior art**, not as a proven source or
copying relationship. It is another candidate to compare during any redesign
of the local GTT workaround.

**Provenance and credit:**

- Maintainer authorship: Alisha Faye (HelaFaye) identifies this as original MI50-project work, developed as a downstream change to Linux AMDGPU. The current rewritten repository snapshot records Alisha Faye as its author and committer.
- The patch uses Linux DMA/TTM mechanisms (`dev_is_dma_coherent`, `ttm_write_combined`, and the TTM GTT mapping path). It is not presented as a cherry-pick or port of a particular upstream kernel commit. Similar prior art by Joshua Warren is documented above and remains separately credited; no copying relationship is claimed without evidence.

**Validation status:** The project documentation records that the patch applies to Linux v6.12, v6.18, v7.3, and mainline, and compiles for arm64 against v6.12. It has **not** been validated on the actual Orange Pi 5 Plus + MI50 hardware. This is an experimental project patch, not an upstream Linux fix.

### `patches/0002-amdgpu-log-vega20-sriov-detection.patch`

**Purpose:** Diagnostic-only instrumentation for the RK3588 + Vega20/MI50
first-boot investigation. Against Linux 6.18.70 commit
[`faea3d7bf80f735e5d82e7aff9702cf9001fdb07`](https://github.com/gregkh/linux/commit/faea3d7bf80f735e5d82e7aff9702cf9001fdb07),
it logs the raw `mmRCC_IOV_FUNC_IDENTIFIER` register value and whether it
equals `0xffffffff`, the derived VF/IOV bits, PCI Command status and value,
and BAR0/BAR2/BAR5 resource start/end/flags during Vega20 virtualization
detection. It separately logs the MCBP module parameter, detected-VF state,
and final MCBP decision.

This is original MI50-project diagnostic instrumentation by Alisha Faye. It
does not change VF classification, MCBP policy, BAR assignment, or hardware
behavior. In particular, it does not suppress the VF path or try to override
the driver's forced-MCBP behavior for VFs. The purpose is to distinguish a
live register value from an inaccessible-MMIO all-ones read and correlate
that observation with PCI memory decoding and the three relevant BARs.

The register address is derived from the pinned headers, not guessed:
`vega20_ip_offset.h` defines `NBIO_BASE__INST0_SEG2 = 0x0D20`, while
`nbio_7_4_offset.h` defines `mmRCC_IOV_FUNC_IDENTIFIER = 0x00C5` with
`BASE_IDX 2`. `RREG32_SOC15(NBIO, 0, ...)` therefore resolves to dword
index `0x0DE5`, or byte offset `0x3794` in BAR5. `0xDE5` is not itself a
byte offset. AMDGPU maps BAR5 for register MMIO on Vega20, while BAR0 is the
VRAM aperture and BAR2 is the doorbell aperture. A set VF bit alone is not
proof of a real VF when the MMIO transaction may be returning all ones.

**Validation boundary:** The patch is pinned to the exact Linux 6.18.70 source
revision above. The diagnostic branch now stages it in the Armbian 6.18
kernel patch directory. Its kernel-stage audit requires a byte-identical
canonical/staged patch, a successful reverse-check against the built source,
a patch-application marker in the raw Armbian command log, and compilation
markers for `amdgpu_virt.o` and `amdgpu_device.o`. The prior standalone ARM64
object-compile job passed, but the new integrated image pipeline still needs
its exact-head CI run and a physical image boot. No physical MMIO read, BAR
resize, VBIOS flash, or GPU qualification is implied.

The companion `scripts/mi50-bringup-pci.py` helper collects PCI_COMMAND,
BAR0/BAR2/BAR5 resources, ReBAR masks, VBIOS version and the cached AMDGPU
debugfs ROM. If debugfs is unmounted it attempts a read-only mount and does
not fall back to a writable mount; an existing mount is left untouched and
its read-only state is recorded. It stats but never enables/reads the PCI ROM
sysfs attribute, and its optional BAR5 probe is read-only and restricted to
the single derived VF-detection dword. The cached VBIOS reader uses a bounded
content read (2 MiB + 1 byte) rather than trusting inode `st_size`, which may
remain zero for the debugfs blob interface. The collector syncs its baseline
report before running the BAR5 probe.

## ARM PCIe / external-GPU prior art and reuse assessment

**Current status: we are not yet applying these external patchsets.** The active Armbian build instructions apply only our local GTT patch. We have reused the same general engineering ideas—non-cacheable/write-combined GTT mappings and ARM-specific PCIe handling—but have not imported Mario Bălănică's or Yang Bo's patch files into this repository.

### Mario Bălănică — `arm-pcie-gpu-patches`

Repository: [mariobalanica/arm-pcie-gpu-patches](https://github.com/mariobalanica/arm-pcie-gpu-patches)  
License: GPL-2.0  
Review snapshot: approximately 50 stars / 4 forks; last repository update observed 4 April 2026.

This is the closest platform-level precedent found. Its README says it is based on Ampere Altra Linux patches and has been tested on an **RK3588-based single-board computer with an AMD Radeon RX 580 connected through an M.2-to-PCIe x4 adapter**. It documents patch versions for Linux 6.1, 6.11, and 6.16, says the series was verified through Linux 6.17, and asks users to select the latest patch directory not newer than their kernel. That is direct RK3588 + AMDGPU evidence, but it is **not an MI50/gfx906 test**.

The 6.16 patch set contains four distinct changes:

| Upstream patch | What it does | Relevance to our board | Reuse assessment |
| --- | --- | --- | --- |
| [0001 — ARM64 alignment fault fixups](https://github.com/mariobalanica/arm-pcie-gpu-patches/blob/main/linux/6.16/0001-arm64-mm-Handle-alignment-faults.patch) | Adds an ARM64 exception handler that emulates supported misaligned load/store instructions when Device mappings trigger alignment faults. | Relevant where RK3588 PCIe MMIO requires strict alignment but userspace or kernel code performs unaligned accesses. | Strong candidate. Large and correctness-sensitive; review the emulated instruction coverage and performance cost before enabling. |
| [0002 — force Device mappings for PCIe MMIO](https://github.com/mariobalanica/arm-pcie-gpu-patches/blob/main/linux/6.16/0002-arm64-mm-Force-Device-mappings-for-PCIe-MMIO.patch) | Converts relevant PCIe MMIO mappings from Normal-NC to Device-nGnRE and identifies PCI resource ranges. | Directly addresses RK35xx PCIe outbound transactions that cannot tolerate unaligned accesses. It is designed to pair with patch 0001. | Strong candidate, but test together with 0001 and validate BAR/MMIO access paths. |
| [0003 — force write-combined DMA mappings](https://github.com/mariobalanica/arm-pcie-gpu-patches/blob/main/linux/6.16/0003-drm-Force-writecombined-mappings-for-DMA.patch) | Adds `CONFIG_DRM_FORCE_DMA_WRITE_COMBINED_MAPPINGS`, changing all cached TTM pages to write-combined and enabling the DRM WC helper. | Addresses non-coherent ARM PCIe DMA/GTT cache behaviour. | Conceptually overlaps with our local patch. Do **not** stack it with our patch without a deliberate cache-policy decision; its global TTM scope is broader. |
| [0004 — disable Rockchip PCIe root-port BARs](https://github.com/mariobalanica/arm-pcie-gpu-patches/blob/main/linux/6.16/0004-PCI-dwrockchip-Disable-root-port-BARs.patch) | Clears root-port BARs so they do not consume PCI MMIO address space. | Potentially useful if RK3588 root-port BAR reservations are reducing the available aperture for the MI50's large BAR. | Conditional candidate. First confirm the root-port BAR reservations in `lspci -vv` and the kernel resource tree; do not apply blindly. |

Their README says `CONFIG_ARM64_FORCE_PCIE_MMIO_DEVICE_MAPPINGS` can affect performance and should be disabled when unaligned PCIe accesses already work, and warns that `CONFIG_DRM_FORCE_DMA_WRITE_COMBINED_MAPPINGS` may cause problems on coherent PCIe systems that ignore NoSnoop. This is why we should treat the patch set as a set of selectable workarounds, not a single unconditional bundle.

**Our local GTT patch versus Mario's patch 0003:** both choose write-combined TTM caching for memory shared with the GPU. Ours changes the AMDGPU GTT creation path only, selecting `ttm_write_combined` when `dev_is_dma_coherent(adev->dev)` is false. Mario's patch changes generic TTM initialization for all cached TTM pages behind a Kconfig option and changes the DRM WC capability helper. They are not the same diff or scope. Our narrower device-specific approach is a reasonable candidate to retain, but we still need runtime validation; Mario's patch provides proven RK3588-oriented prior art and a useful comparison implementation.

### Ampere Computing — original ARM64 alignment/PCIe work

Mario's patch set is based on the [Ampere Altra PCIe erratum patch repository](https://github.com/AmpereComputing/linux-ampere-altra-erratum-pcie-65). The original patch series was authored by **D. Scott Phillips** of Ampere Computing in February 2024. It adds the ARM64 alignment-fault emulation code (copyright notice: Ampere Computing LLC, 2023) and a Device-mapping workaround for the Altra `PCIE_65` / erratum 82288.

That original erratum is specific to Ampere Altra and must not be enabled on RK3588 as though the hardware had the same erratum. What is reusable is the generic alignment-fixup mechanism and the broader lesson that PCIe MMIO access attributes can affect correctness. Mario's later patch set adapts the ideas for multiple Arm platforms, including RK35xx; it is the more relevant candidate for our board.

### Yang Bo (`yanghaku`) and Jeff Geerling — Raspberry Pi 5 TTM coherency work

In [Raspberry Pi PCIe Devices discussion #756](https://github.com/geerlingguy/raspberry-pi-pcie-devices/discussions/756), Yang Bo (`yanghaku`) posted a Linux Raspberry Pi 6.15.0 AMDGPU patch dated 28 May 2025. The described changes replace a single-page `kmap` path with the `vmap` path and use `pgprot_dmacoherent()` for cached TTM mappings on ARM64. Yang reported an AMD Radeon RX 460 working on a Raspberry Pi 5B, including successful AMDGPU initialization and Vulkan enumeration.

Jeff Geerling later documented and tested a compact TTM-based ARM coherency fix on Raspberry Pi 5 variants in [“Full eGPU acceleration on the Pi 500+ with a 15-line patch”](https://www.jeffgeerling.com/blog/2025/full-egpu-acceleration-on-pi-500-15-line-patch/). This is another useful implementation to compare, but it is not the same patch as Mario's RK3588-oriented set.

The Yang/Geerling approach is an **alternative TTM mapping strategy** to forcing all TTM cached pages to write-combined. It modifies the same TTM mapping layer as Mario's patch 0003 and overlaps the problem addressed by our local GTT patch. Do not combine these strategies blindly. Evaluate them as alternatives with the same cache-coherency tests.

### Coreforge — Raspberry Pi AMDGPU kernel work

James Mackenzie's [15 September 2026 Raspberry Pi 5 Radeon report](https://www.jamesfmackenzie.com/2026/09/15/i-installed-a-modern-radeon-gpu-on-a-raspberry-pi-5/) credits Jeff Geerling and **Coreforge** for earlier ARM64 AMDGPU kernel work, and reports using [Coreforge's `linux` fork](https://github.com/Coreforge/linux), branch `rpi-6.6.y-gpu`. This is useful precedent for the ARM64 alignment and device-mapping problem, but it is a Raspberry Pi kernel fork, not a clean patch series for our Armbian RK3588 kernel.

### What we should reuse, and what we should not

1. **Prioritize a controlled evaluation of Mario's 0001 + 0002 together.** They address the PCIe MMIO alignment/memory-attribute area that our current local GTT patch does not cover, and the patch set has direct RK3588 + Radeon test evidence. First test whether the 6.16 versions apply cleanly to the exact 6.18 and 7.3 kernel trees we target. The upstream README reports verification only through 6.17; do not claim 6.18/7.3 support without our own apply/build checks.
2. **Keep the GTT strategy as a separate A/B decision.** Compare our AMDGPU-specific patch against Mario's generic TTM patch 0003 and Yang/Geerling's `pgprot_dmacoherent()` approach. Do not apply all three together.
3. **Evaluate patch 0004 only from PCI resource evidence.** It is specifically about saving Rockchip root-port BAR space; it may help our large-BAR constraint but must be tested against our board DT and PCI resource layout.
4. **Do not import Ampere's Altra erratum-enable logic.** The source code for generic alignment fixups is reusable with its proper attribution; the Altra PCI ID/erratum mechanism is not evidence of an RK3588 silicon erratum.

The immediate comparison tests should include AMDGPU probe, VRAM BAR assignment, GTT reads/writes, the existing `gpu-parity.sh` and HIP smoke test, unaligned VRAM BAR accesses if exercised by the stack, and performance measurements to quantify alignment-trap or non-cacheable mapping costs. Until those pass on the actual Orange Pi + MI50, these remain candidate integrations rather than validated fixes.



## x86_64-to-AArch64 ROCm cross-build patches

These patches were added in November 2026 as the cross-build script was developed in milestones. They are local adaptations against the ROCm 6.3.3 source tags, recorded in the following commits.

| Patch | Local purpose | Maintainer attribution |
| --- | --- | --- |
| `0001-rocminfo-cross-system-processor.patch` | Use `CMAKE_SYSTEM_PROCESSOR` (target) rather than `CMAKE_HOST_SYSTEM_PROCESSOR` when deciding whether target-specific 64-bit compiler flags apply. | Alisha Faye (original project adaptation) |
| `0002-rocr-runtime-aarch64-intrinsics.patch` | Replace x86-only pause/store-fence intrinsic call sites in ROCR with architecture-selected helpers; add AArch64 `yield` and `dsb st` implementations, retaining x86 intrinsics. | Alisha Faye (original project adaptation) |
| `0003-device-libs-cmake4-cmp0053.patch` | Preserve the old CMake policy before 4.0, but use the supported NEW policy under CMake 4.0 and later. This is a CMake-version compatibility adjustment, not an ARM instruction patch. | Alisha Faye (original project adaptation) |
| `0004-comgr-cross-host-tools.patch` | Allow COMGR build-time utilities such as `bc2h` and the Clang used for PCH generation to be supplied as host-native tools rather than treating target-built tools as executable on the x86_64 build host. | Alisha Faye (original project adaptation) |
| `0005-clr-cross-host-tools-and-hip-config.patch` | Pass the configured target triple to compiler-runtime discovery and the HIPRTC `llvm-mc` invocation in CLR's generated/build configuration. | Alisha Faye (original project adaptation) |
| `0006-hip-lang-config-cross-target.patch` | Pass the HIP/C++ target triple when HIP language configuration queries the compiler for compiler-rt builtins. | Alisha Faye (original project adaptation) |
| `0007-clr-aarch64-memory-barriers.patch` | Add architecture-specific barriers for the host-side sentinel/readback paths: AArch64 `dsb st` / `dsb sy`, and PowerPC `eieio` / `sync`, while retaining x86 fences. | Alisha Faye (original project adaptation) |

The source code being changed comes from the ROCm 6.3.3 component repositories (including [rocminfo](https://github.com/ROCm/rocminfo/tree/rocm-6.3.3), [ROCR-Runtime](https://github.com/ROCm/ROCR-Runtime/tree/rocm-6.3.3), [llvm-project](https://github.com/ROCm/llvm-project/tree/rocm-6.3.3), [clr](https://github.com/ROCm/clr/tree/rocm-6.3.3), and [HIP](https://github.com/ROCm/HIP/tree/rocm-6.3.3)). These are **our downstream diffs against those sources**, not upstream patches authored by those repositories.

The AArch64 barrier instructions are based on the Arm architecture's instruction and memory-barrier model; the patch files do not cite a separate third-party implementation from which the changes were copied. Barrier selection is a correctness-sensitive change and remains subject to target-hardware validation. In particular, do not infer that an architecture mnemonic alone proves the required PCIe/device ordering for this board.

### HIP graph wrapper compatibility patches

- `0010-clr-hip-version-script-combined.patch` is an earlier combined attempt to adjust CLR's version-script symbol patterns.
- `0011-clr-hip-graph-api-forwarders.patch` is the replacement used by the cross-build script. It adds forwarding definitions in `hip_table_interface.cpp` for graph APIs and adjusts the version script to match C++-mangled names.

These are **not ARM64-specific instruction patches**. They address a source/API forwarding and symbol-export gap encountered in the cross-build path. The script's `apply_clr_hip_graph_api_patch()` helper reverses the legacy `0010` patch if present and applies `0011`. Treat `0010` as superseded; do not apply both as a cumulative series.

For context, ROCm 6.3.3's CLR source already declares/exports several of these graph API names in its version script, while the forwarding layer in `hip_table_interface.cpp` was incomplete. A later upstream change, [ROCm/rocm-systems commit `666d066`](https://github.com/ROCm/rocm-systems/commit/666d066f964d9a206ce0080ac155de0a1a285a90) / [PR #15085](https://github.com/ROCm/rocm-systems/pull/15085), fixes missing runtime dispatch-table entries for the eight external-semaphore graph APIs in newer upstream code. That upstream change is related API history, **not the source of our patch**: it changes dispatch-table initialization and argument validation, whereas our 6.3.3 downstream patch adds the wrapper forwarders and symbol-map adjustments.

## Other gfx906 patch: not an ARM64 patch

`patches/0001-bitsandbytes-disable-hipblaslt-gfx906.patch` is a separate gfx906 workload compatibility patch. It adds a bitsandbytes build option to avoid HIPBLASLt, whose gfx906 device-library payload is unavailable in the configurations documented by this project. It is not used by the ROCm ARM64 native or cross-build scripts and should not be grouped with the ARM64 port patches.

Its changes are maintained as original MI50-project work by Alisha Faye. The patch changes bitsandbytes build configuration; bitsandbytes source and its MIT license remain separately attributed.

## Related upstream and community work — credited, but not patch origins

The following work provides relevant upstream groundwork or a useful gfx906 reference. We found no evidence that our ARM64 patch series was copied from these projects.

- **AMD ROCm / TheRock maintainers and contributors.** Our TheRock experiment consumes upstream TheRock and ROCm components; all compiler/runtime/library implementation ownership remains with those upstream projects. Relevant gfx-family history includes [TheRock PR #3564](https://github.com/ROCm/TheRock/pull/3564) (Luc Bruni / `lucbruni-amd`, gfx900-family enablement), [PR #5715](https://github.com/ROCm/TheRock/pull/5715) (Brad Pepers / `BradPepersAMD`, rocWMMA build-fix context for gfx900/gfx906/gfx101X), and [PR #8523](https://github.com/ROCm/TheRock/pull/8523) (Sa Faizal / `sa-faizal`, updating GPU support from published tarballs). These are upstream target/build-system contributions, not AArch64 port patches used by this repository.
- **mixa3607 — [ML-gfx906](https://github.com/mixa3607/ML-gfx906).** At the time of this review the repository showed roughly 395 stars and 42 forks and published TheRock-based gfx906 packages/images for Radeon VII / MI50 / MI60. Its documentation shows Ubuntu 24.04 package/image workflows for TheRock 7.14, 10.0, and 10.1. We did not find an explicit ARM64 build-host claim in its build documentation, so it is a strong gfx906/TheRock reference but **not evidence of an ARM64 TheRock host build** and not the source of our cross patches.
- **Linux kernel DMA/TTM and Arm architecture documentation.** The kernel patch is expressed in terms of existing Linux DMA coherency and TTM memory-caching APIs; the AArch64 barrier additions use architectural instructions. Those standards and upstream APIs are the technical basis, not a claim that a specific external patch was copied.

## gfx906 direct-dispatch, HSA shim, and QLoRA source references

The experimental direct-dispatch files, later headers and ABI checks are original MI50-project work maintained by Alisha Faye. The upstream references below establish the ABI
and hardware definitions used for cross-checking; they are not claims that
Linux, AMD, LLVM, Mesa, or ROCR authored our dispatcher or shim.

### Direct DRM / PM4 / SDMA dispatcher

- `experiments/gfx906/dispatch_gfx906.cpp` and
  `experiments/gfx906/gfx9_pm4.hpp` are project-authored experimental code.
  PM4 packet types/opcodes and GFX9 cache-control fields are cross-checked
  against Linux v6.12 AMDGPU definitions:
  [`soc15d.h`](https://github.com/torvalds/linux/blob/v6.12/drivers/gpu/drm/amd/amdgpu/soc15d.h)
  and [`gfx_v9_0.c`](https://github.com/torvalds/linux/blob/v6.12/drivers/gpu/drm/amd/amdgpu/gfx_v9_0.c).
- GFX9 register offset names and values are cross-checked against Linux's
  generated [`gc_9_0_offset.h`](https://github.com/torvalds/linux/blob/v6.12/drivers/gpu/drm/amd/include/asic_reg/gc/gc_9_0_offset.h)
  and [GFX9 register masks](https://github.com/torvalds/linux/tree/v6.12/drivers/gpu/drm/amd/include/asic_reg/gc).
- Vega20 SDMA v4.x COPY_LINEAR packet field layout is cross-checked against
  Linux's [`vega10_sdma_pkt_open.h`](https://github.com/torvalds/linux/blob/v6.12/drivers/gpu/drm/amd/amdgpu/vega10_sdma_pkt_open.h)
  and the [`sdma_v4_0.c`](https://github.com/torvalds/linux/blob/v6.12/drivers/gpu/drm/amd/amdgpu/sdma_v4_0.c)
  implementation.
- Host-side submission uses the public
  [`libdrm_amdgpu` API](https://gitlab.freedesktop.org/mesa/drm), not Mesa's
  RADV or radeonsi implementation code. RADV/radeonsi are related open-source
  implementations and comparison backends elsewhere in the wider project;
  this direct-dispatch experiment does not copy their source.

### Code-object V5 and AMDGPU ELF ABI

- `experiments/gfx906/gfx9_code_object_v5.hpp` is a small project helper for
  the `vec_add` test; it is not a general-purpose code-object loader.
- Kernel descriptor, kernarg, hidden-argument and target ABI details are
  cross-checked against the pinned
  [LLVM AMDGPUUsage guide](https://github.com/ROCm/llvm-project/blob/rocm-6.3.3/llvm/docs/AMDGPUUsage.rst)
  and the ROCm LLVM
  [AMDGPU ELF relocation definitions](https://github.com/ROCm/llvm-project/blob/rocm-6.3.3/llvm/include/llvm/BinaryFormat/ELFRelocs/AMDGPU.def).
  The local relocation constants in the shim are a selected subset; the shim
  does not implement the complete AMDGPU relocation model.

### Partial HSA / ROCR ABI shim

`experiments/gfx906/hsa_drm_shim.cpp` contains locally declared C ABI types,
status values, AQL packet structures and a limited set of functions. The
reference ABI is AMD's
[ROCR-Runtime `hsa.h`](https://github.com/ROCm/ROCR-Runtime/blob/rocm-6.3.3/runtime/hsa-runtime/inc/hsa.h)
and
[`hsa_ext_amd.h`](https://github.com/ROCm/ROCR-Runtime/blob/rocm-6.3.3/runtime/hsa-runtime/inc/hsa_ext_amd.h),
pinned here to **`rocm-6.3.3`**, matching this project's native ROCm source
baseline. The shim is not a copied implementation of ROCR and is not a
drop-in `libhsa-runtime64.so`.

The official public headers
[`hsa.h`](https://github.com/ROCm/ROCR-Runtime/blob/rocm-6.3.3/runtime/hsa-runtime/inc/hsa.h),
[`hsa_ext_amd.h`](https://github.com/ROCm/ROCR-Runtime/blob/rocm-6.3.3/runtime/hsa-runtime/inc/hsa_ext_amd.h),
and
[`AMDHSAKernelDescriptor.h`](https://github.com/ROCm/ROCR-Runtime/blob/rocm-6.3.3/runtime/hsa-runtime/loader/AMDHSAKernelDescriptor.h)
carry the **University of Illinois/NCSA Open Source License** and AMD
copyright notices. Those headers are **not vendored** in this repository; the
shim and code-object helper maintain a partial local ABI representation and
cross-check key values/layouts with compile-time assertions and tests. Do not
add an MIT SPDX identifier to these files on the basis of the
Earlier research comment. If the actual upstream headers are ever copied into
the repository, preserve their full NCSA license and copyright notices.

During this review, the local shim's status-code constants were found to
differ from the pinned `rocm-6.3.3` ABI for
`HSA_STATUS_ERROR_OUT_OF_RESOURCES`,
`HSA_STATUS_ERROR_NOT_INITIALIZED`,
`HSA_STATUS_ERROR_INVALID_ISA`, and
`HSA_STATUS_ERROR_INVALID_SYMBOL_NAME`. These values have been corrected
against upstream, and compile-time checks now guard the principal status
values, `hsa_queue_t`, kernel-dispatch packet, barrier packet, and relevant
field offsets. This does not substitute for broader HSA ABI conformance or
real ROCr interoperability testing.

### PyTorch, bitsandbytes, and ROCm component builds

- `scripts/build-rocm-math-and-torch.sh` builds upstream ROCm component
  repositories at their `rocm-6.3.3` tags and PyTorch at `v2.5.1`.
  Its use of `python3 tools/amd_build/build_amd.py`, HIP architecture
  environment variables and CMake options follows the upstream PyTorch /
  ROCm build systems; the script and selected configuration are project
  integration work.
- `scripts/build-bitsandbytes-gfx906.sh` checks out
  [bitsandbytes](https://github.com/bitsandbytes-foundation/bitsandbytes)
  at the pin in the script and configures its upstream HIP backend with
  `COMPUTE_BACKEND=hip` and `BNB_ROCM_ARCH=gfx906`. The local optional
  hipBLASLt patch is separately attributed in the patch section above.
- The extended stack builds **MIOpen**, not MIVision. It should not be
  described as an MIVision port.

### MI50 hardware, VBIOS, and operational community references

- **`evilJazz` — [MI50 32 GB VBIOS matrix](https://gist.github.com/evilJazz/14a4c82a67f2c52a6bb5f9cea02f5e13).**
  The gist consolidates community testing of VBIOS variants, ReBAR support,
  BAR-visible VRAM, PCIe generation, P2P and power limits. It explicitly says
  its tested matrix applies to original AMD PCBs, not every simplified
  aftermarket PCB. It thanks **Merom Green** in the gfx906 Discord community
  for providing `V420.rom`. Our hardware guide uses this as a community
  reference, not as a guarantee for every MI50 board.
- **`nullkalahar` — [mi50-rocm7](https://github.com/nullkalahar/mi50-rocm7).**
  This MI50-specific community guide documents ROCm 7 installation and
  restoration of roughly 156 gfx906 rocBLAS/Tensile assets from a ROCm 6.4-era
  package. It also reports a 150–180 W power-limit range and a gfx906
  dynamic-VMM limitation. These are that project's observations and advice,
  not measurements made by this repository or AMD support statements. The
  repository has no declared license in its GitHub metadata or root file
  listing; we link to it but do not copy its scripts or tensor binaries.
- **Raffaele Spezia — [local-llm-inference-lab](https://github.com/RaffaeleSpezia/local-llm-inference-lab).**
  Its MI50 guide advises graceful process shutdown, avoiding `SIGKILL`, and
  trying `HSA_ENABLE_SDMA=0` for occasional freezes during heavy DMA
  transfers. This is anecdotal troubleshooting guidance; it does not establish
  a universal MI50 reset bug or prove a root cause. The repository's
  `License.md` identifies the material as CC BY-NC 4.0; we link rather than
  reproduce its text or code.
- **Interfacing Linux — [AMD GPU on the ROCK 5 ITX+ (RK3588)](https://interfacinglinux.com/community/sbchardware/amd-gpu-on-the-rock-5-itx-rk3588/).**
  This report independently describes two RK3588 eGPU constraints: lack of
  PCIe cache coherency and limited prefetchable PCIe address space, and points
  readers to Mario Bălănică's patch set. It corroborates the general problem
  class, but does not establish our exact 1 GiB window calculation or
  `-ENOTSUPP` resize refusal; those come from our board device-tree and Linux
  PCI resource investigation, not from that forum report.
`daimonionnn/amd-vega-rocm-vulkan-llm-toolkit`
([repository](https://github.com/daimonionnn/amd-vega-rocm-vulkan-llm-toolkit))
is a separate Vega 8 (gfx90c, run with a gfx900 override) / discrete Vega 10
(gfx900) project. Its ROCm 6.3.4 Tensile package and backport findings are for
**gfx900**, including MI25-class discrete Vega 10 testing; they are not
evidence that ROCm 6.3.4 shipped MI50/gfx906 kernels. It is not a source for
this project's gfx906 code or kernel files.

## Maintainer authorship and upstream provenance

The maintainer, Alisha Faye (HelaFaye), declares authorship of original MI50-project code and downstream adaptations unless a specific upstream source, contributor, copied implementation or adapted component is identified in this document. The rewritten repository snapshots record Alisha Faye as author and committer.

This declaration does not transfer ownership of Linux, ROCm, Armbian or other upstream code. The local Linux patches remain GPL-2.0-only kernel-derived changes, and the ROCm patches remain subject to the exact component licenses listed in the inventory. Related prior art by external contributors remains separately credited.

The patch series has not been accepted upstream. It remains downstream experimental work until each patch is reviewed against the current component sources, the cross-build is reproducible, and the runtime is validated on the intended system. No DCO sign-off is implied by the maintainer's authorship declaration.


## 2026-12-17 — license cross-check and patch-header hold

The exact ROCm 6.3.3 component tag commits and their license files were inspected for this review. The corrected component assignments are:

- `rocminfo` (`245f5e7d21f7a49c89a2ff304eaa80131c33dbf9`), `ROCR-Runtime` (`637eaec61186cc1f73480d99095ac4a3b2597242`) and `ROCm-Device-Libs` under `llvm-project` (`e5bf7e55c91490b07c49d8960fa7983d864936c4`) use NCSA license texts at those exact pins.
- `CLR` (`a9a80e791da96df2abca177321d11a0af5f1064a`) and `HIP` (`4f263b6e90770c55c694af6beb0924db084b952f`) carry MIT license files for the patch targets.
- `amd/comgr/LICENSE.txt` at the pinned LLVM/ROCm tree is preserved as the exact component license text. AMD's current ROCm component index labels Comgr NCSA; do not replace the exact version-specific file with a guessed SPDX expression.
- The bitsandbytes patch target is pinned in the build script to `f81c74f4496f16fe98a8939ceb50accd77c16e1c`; the exact `LICENSE` at that pin is MIT.

See `../THIRD_PARTY_INVENTORY.md` for the detailed path/revision table.

The AMDGPU GTT patch, Vega20 diagnostic patch, and HDMI kernel patch identify
`Alisha Faye <1487129+HelaFaye@users.noreply.github.com>` as their patch
author. No DCO `Signed-off-by` line has been added. The maintainer must
explicitly provide that certification before any upstream submission; it is
not implied by the patch author field. The software cross-build patches are
original MI50-project adaptations by Alisha Faye, while their modified ROCm
components retain the upstream component licenses.

This review does not establish actual target hardware behavior, and the third-party inventory is not a generated installed-prefix/image SBOM.
