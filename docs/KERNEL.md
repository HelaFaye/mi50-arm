# Kernel

## Base

- Use **Armbian with a mainline kernel**. As of November 2026, rockchip64
  `current` is 6.18 and `edge` is 7.3. The patch below applies to 6.12,
  6.18, 7.3 and 7.4-rc mainline.
- **Boot with Device Tree**, which is the Armbian default. ACPI through
  edk2-rk3588 also works, and its PCIe tables already declare `_CCA = 0`, but
  you don't need custom UEFI firmware for any of this.
- **Stock Armbian rockchip64 kernels don't build amdgpu at all.** Neither
  `linux-rockchip64-current.config` nor `-edge.config` mentions it, so you
  must build your own kernel.

## Building the kernel with Armbian

This repo ships an Armbian build extension, [`armbian/extensions/mi50-amdgpu.sh`](../armbian/extensions/mi50-amdgpu.sh).
It enables the options below through Armbian's `custom_kernel_config` hook,
and it selects the full firmware package:

```bash
git clone --depth 1 https://github.com/armbian/build && cd build
mkdir -p userpatches/extensions userpatches/kernel/archive/rockchip64-7.3   # 7.3 = edge; 6.18 = current
cp ../mi50-arm/armbian/extensions/mi50-amdgpu.sh userpatches/extensions/
cp ../mi50-arm/patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch userpatches/kernel/archive/rockchip64-7.3/
./compile.sh kernel BOARD=orangepi5plus BRANCH=edge ENABLE_EXTENSIONS=mi50-amdgpu
```

The patch directory is `archive/<family>-<KERNEL_MAJOR_MINOR>`. Check the
version for your branch in `config/sources/families/include/rockchip64_common.inc`.

> Don't put a partial `userpatches/linux-rockchip64-edge.config` in place. That
> file **replaces** the whole kernel config, not just the lines in it.

Options the extension sets (it was tested by applying them to Armbian's
rockchip64 config and running `olddefconfig`):

| Option | Why |
| --- | --- |
| `DRM_AMDGPU=m` | the driver |
| `HSA_AMD=y` | KFD, which provides `/dev/kfd`. **ROCm can't work without it** |
| `DRM_AMDGPU_USERPTR=y` | ROCm `hipHostRegister` and similar |
| `MEMORY_HOTPLUG`, `MEMORY_HOTREMOVE`, `ZONE_DEVICE`, `DEVICE_PRIVATE`, `HSA_AMD_SVM` | optional HMM-based SVM (HIP managed memory). Armbian leaves memory hotplug off, so the dependencies must be enabled explicitly |
| `DRM_AMDGPU_SI=n`, `DRM_AMDGPU_CIK=n` | not needed |

`HMM_MIRROR`, `MMU_NOTIFIER` and `DRM_TTM` are selected automatically.

## Firmware

amdgpu needs the `amdgpu/vega20_*.bin` blobs at probe time. On Armbian, use
`armbian-firmware-full` (the extension selects it for images). On plain
Debian, install `firmware-amd-graphics` from the `non-free-firmware`
component; on Ubuntu, `linux-firmware`. If amdgpu ends up in the initramfs,
run `update-initramfs -u` afterwards.

## Boot parameters (eGPU stability)

Add these to `extraargs=` in `/boot/armbianEnv.txt`, or to GRUB's cmdline if you
boot through UEFI:

```
pcie_aspm=off amdgpu.runpm=0 amdgpu.aspm=0
```

If `dmesg` shows `arm-smmu-v3 ... event 0x10` (translation faults) for the GPU,
also try `iommu.passthrough=1`.

## BAR handling

amdgpu tries on its own to *grow* BAR0 to the full VRAM size
(`amdgpu_device_resize_fb_bar`). When the window is too small, it logs
`Not enough PCI address space for a large BAR.` and keeps the old size, so a
card that boots with a 256 MiB BAR just works. However, amdgpu **skips** that
logic when the VBIOS already advertises a BAR as large as VRAM. On RK3588 such
a BAR is left unassigned, so you have to shrink it yourself first
([HARDWARE.md](HARDWARE.md#bar-space)).

## The coherency problem

RK3588's PCIe doesn't snoop CPU caches. The DMA API handles that for drivers
that use it properly (`dma_map_*` does cache maintenance). amdgpu, however,
maps the system memory it shares with the GPU (GTT) as **cached** CPU memory
and relies on the PCIe link being coherent. The DRM core deliberately disables
the write-combined option on arm64 (`drm_arch_can_wc_memory()` returns
`false`). On a non-coherent host, the CPU and GPU then see different data.
Typical symptoms:

- `amdgpu: ring gfx/comp/sdma test failed` or IB test timeouts during probe
  (`check-mi50.sh` flags these)
- fence timeouts or GPU hangs under load
- garbage output or NaNs from llama.cpp on otherwise healthy kernels

### The patch

[`patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch`](../patches)
maps GTT buffer objects write-combined (Normal-NC on arm64) instead of cached
whenever `dev_is_dma_coherent()` is false.

**Provenance:** This patch was introduced in
[commit `76bf236`](https://github.com/HelaFaye/mi50-arm/commit/76bf23623f86f31d1686e37c9aa70f52acc044e0).
GitHub records `claude` as its author/committer; the commit message credits
**Claude Opus 5.5** as co-author and links the
[development session](https://claude.ai/code/session_01C3b4bBBnrZp7hzqvS3ZaP7).
It is a project-specific experimental patch using Linux DMA/TTM APIs.

**Related prior art:** Joshua Warren's earlier
[`aurora-silicon/linux` commit `ad99d32`](https://github.com/aurora-silicon/linux/commit/ad99d32f4da8ea84119bd1d96260ffb70389b4f4)
also selects write-combined GTT mappings when the PCI device is non-coherent,
but additionally requires a non-posted BAR and targets Apple Silicon PCIe
tunnels. Our condition is broader and RK3588-oriented. The local commit does
not cite that work, so we cannot prove a derivation; it is credited as
preceding related prior art. Full comparison is in
[PATCH-PROVENANCE.md](PATCH-PROVENANCE.md).

- **Tested:** applies to v6.12, v6.18, v7.3 and mainline, and compiles for
  arm64 against v6.12. **Not yet tested:** running on hardware.
- **Why it should be sufficient for GTT:** it follows the same model as
  arm64's own `dma_alloc_coherent` on non-coherent devices. The kernel's
  cacheable linear-map alias stays, but TTM DMA-maps each page with
  `dma_map_page()` whenever a buffer is populated, which cleans dirty lines
  (including the zeroing TTM does). After that, every CPU access goes through
  the non-cacheable alias.
- **What it doesn't cover:** *userptr* memory, meaning ordinary user pages
  registered with the GPU. These stay CPU-cached. This matters for ROCm
  (next section) and for Vulkan's `VK_EXT_external_memory_host`.

### Related RK3588 eGPU patches (not currently enabled here)

Before extending our local kernel patch, compare it with
[Mario Bălănică's `arm-pcie-gpu-patches`](https://github.com/mariobalanica/arm-pcie-gpu-patches).
That GPL-2.0 patch set has direct RK3588 + AMD Radeon RX 580 test evidence.
It contains separate changes for ARM64 alignment fixups, forcing Device
mappings for PCIe MMIO, forcing write-combined TTM mappings, and optionally
disabling Rockchip root-port BARs. See
[PATCH-PROVENANCE.md](PATCH-PROVENANCE.md) for each patch's purpose, the
Ampere Computing lineage, Yang Bo / Jeff Geerling's alternative Raspberry Pi
TTM approach, and current reuse status.

**We are not applying Mario's patch set yet.** Our build currently applies only
the local AMDGPU-specific GTT caching patch above. In particular:

- Evaluate Mario's 6.16 alignment-fixup and PCIe Device-mapping patches
  together. The upstream patch author reports verification through Linux
  6.17; our 6.18 and 7.3 trees need separate apply/build validation.
- Do not combine our local GTT patch, Mario's generic
  `DRM_FORCE_DMA_WRITE_COMBINED_MAPPINGS` patch, and the Yang/Geerling
  `pgprot_dmacoherent()` TTM approach without choosing and testing one cache
  policy. They overlap and modify shared TTM behaviour.
- Consider Mario's optional Rockchip root-port BAR patch only if PCI resource
  inspection shows root-port BAR reservations consume address space needed
  by the MI50.

The alignment-fixup handler is complex and incurs extra work for emulated
unaligned operations. The Device-mapping approach may expose accesses that
were previously tolerated but incorrectly issued. Neither should be enabled
without running the PCIe probe, VRAM/GTT integrity, GPU parity, and workload
tests. The published RK3588 test uses an RX 580, not our MI50, so it is strong
platform precedent rather than proof of gfx906 hardware compatibility.

### ROCm needs one more setting

By default, libhsakmt (ROCm's thunk library) allocates **all pageable host
memory** as userptr. That includes AQL queues, signals, kernel arguments and
`hipHostMalloc` (see `fmm_allocate_host_gpu` in ROCR-Runtime
`libhsakmt/src/fmm.c`). So with only the kernel patch, ROCm would still
break. Set

```bash
export HSA_USERPTR_FOR_PAGED_MEM=0
```

This makes libhsakmt allocate those buffers as kernel GTT BOs, which the patch
maps write-combined. `scripts/rocm-env.sh` sets it. `HSA_DISABLE_CACHE=1`
additionally marks host memory as uncached on the GPU side; try it if results
are still wrong.

### Alignment faults

If you see `Unhandled fault: alignment fault`, or SIGBUS in Mesa or ROCm, when
the CPU writes to VRAM through BAR0, user space may be making unaligned
accesses to PCIe Device memory. This class of issue has been addressed in the
Raspberry Pi community's AMDGPU work and in Mario Bălănică's RK3588-oriented
ARM PCIe patch set. Capture the exact backtrace and kernel version before
choosing a fix; see the candidate patches and attribution in
[PATCH-PROVENANCE.md](PATCH-PROVENANCE.md).

## Checks

```bash
sudo ./scripts/check-mi50.sh
sudo dmesg | grep -iE 'amdgpu|kfd' | head -50
```

A healthy probe ends with `[drm] Initialized amdgpu ...` and
`kfd kfd: amdgpu: added device 1002:66a1`.
