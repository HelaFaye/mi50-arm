# MI50 on ARM64: running LLMs on an AMD Instinct MI50 32GB from an RK3588 board

This repo has notes, scripts and experimental patches for running LLM
inference (llama.cpp) on an **AMD Instinct MI50 (Vega 20, gfx906)** attached to an
**ARM64** host. The main target is an **Orange Pi 5 Plus (RK3588)** with the card
on an M.2 to OCuLink adapter. Most of it also applies to other aarch64 hosts.
Patch origins, commit-level credits, upstream references and validation limits
are recorded in [docs/PATCH-PROVENANCE.md](docs/PATCH-PROVENANCE.md).

> **Status: not yet run on an MI50.** Everything that can be tested without the
> card has been; [TESTING.md](TESTING.md) lists exactly what was run and what
> remains. On real hardware, run `scripts/check-mi50.sh` first and keep its
> output.

## The short version

```
 MI50 ── OCuLink ── M.2 (PCIe 3.0 x4) ── RK3588 ── Linux (mainline, DT boot)
                                                     │
                                                     ├─ amdgpu + KFD  (kernel)
                                                     │
                     ┌───────────────────────────────┴───────────────────┐
             Mesa RADV (Vulkan)                                 ROCm 6.3.3 built from source
             llama.cpp -DGGML_VULKAN=ON   ◄── start here        llama.cpp -DGGML_HIP=ON
```

1. **Run the GPU on the host or in an LXC container, not in a VM.** VFIO
   passthrough on RK3588 cannot work: the kernel refuses to hand a device to
   VFIO unless its IOMMU reports cache coherency, and RK3588's PCIe SMMU
   doesn't. Proxmox still works if you share the GPU into an LXC container
   with `pct set <id> -dev0 /dev/kfd,...` (see [docs/PROXMOX.md](docs/PROXMOX.md),
   which covers the official Proxmox VE 9.2 arm64 build and the community port).
2. **Check the VRAM BAR before anything else.** The RK3588 PCIe 3.0 x4
   controller has only a **1 GiB** 64-bit memory window. If the MI50 asks for a
   32 GiB BAR, it won't fit, and amdgpu will never load. See
   [docs/HARDWARE.md](docs/HARDWARE.md#bar-space).
3. **The kernel driver is the real risk.** RK3588 PCIe is not cache-coherent,
   and stock amdgpu assumes it is. Stock Armbian kernels also don't build
   amdgpu at all. [docs/KERNEL.md](docs/KERNEL.md) explains our current
   experimental GTT patch and the external RK3588 patch set from Mario
   Bălănică that we are evaluating but have not yet enabled. For ROCm, the GTT
   workaround must be paired with `HSA_USERPTR_FOR_PAGED_MEM=0`.
4. **Get Vulkan working first.** llama.cpp's Vulkan backend runs on Mesa RADV,
   which supports gfx906 and ships as an arm64 package. It needs no ROCm at all.
   If Vulkan works, the kernel side is healthy.
5. **Build ROCm only if you want it.** AMD does not publish an official
   aarch64 ROCm 6.3.3 package set for this board. The native script
   `scripts/build-rocm-aarch64.sh` builds a minimal stack from source on ARM64;
   it applies no ROCm source patches. The separate
   `scripts/build-rocm-arm64-cross.sh` is an x86_64-to-AArch64 proof of
   concept and applies a downstream patch series. Those are different build
   paths; see [docs/ROCM.md](docs/ROCM.md) and
   [docs/PATCH-PROVENANCE.md](docs/PATCH-PROVENANCE.md).

## Quick start

For a prebuilt ROCm/PyTorch Armbian image, see [docs/ARMBIAN-IMAGE.md](docs/ARMBIAN-IMAGE.md).


```bash
# 0. Hardware: external PSU on first, a blower fan on the MI50 (it is passively cooled)
# 1. Host OS: Armbian (Debian trixie / Ubuntu noble) with a kernel built using
#    armbian/extensions/mi50-amdgpu.sh + patches/0001 (docs/KERNEL.md)
sudo ./scripts/check-mi50.sh            # fix the first FAIL, repeat

# 2. Vulkan path
./scripts/build-llamacpp.sh vulkan
LLAMA_BIN=~/llama.cpp/build-vulkan/bin ./scripts/gpu-parity.sh   # GPU results match the CPU's? (docs/HOST-CPU.md)
~/llama.cpp/build-vulkan/bin/llama-bench -m model.gguf -ngl 99

# 3. ROCm path (optional; takes hours)
./scripts/build-rocm-aarch64.sh
. ./scripts/rocm-env.sh && rocminfo | grep gfx906
hipcc --offload-arch=gfx906 tests/hip-smoke.hip -o /tmp/hip-smoke && /tmp/hip-smoke
./scripts/build-llamacpp.sh hip
```

## What to expect

- **Link:** PCIe 3.0 x4 (about 3.9 GB/s). That's RK3588's limit. It makes
  model loading slow but barely affects token generation once the weights are
  in VRAM.
- **Memory:** with 32 GB of HBM2 you can fully offload models up to about 30B
  parameters at Q4/Q5, or 70B at roughly Q3 with a small context.
- **Host CPU:** the A76 cores matter during prompt processing and sampling.
  Pin llama.cpp to them with its own flags, `-t 4 -C 0xF0 --cpu-strict 1` on RK3588; `scripts/arm-cpu.sh` works
  them out for any ARM board and checks that a build doesn't use instructions the CPU lacks
  ([docs/HOST-CPU.md](docs/HOST-CPU.md)). Every core, or a longer thread spin, may be faster still;
  `scripts/cpu-threads-bench.sh` measures it on your model.
- **mx-llama.cpp:** a llama.cpp fork tuned for gfx906 (weight repack, multi-GPU `-tps`). Build it with
  `LLAMA_FORK=mx ./scripts/build-llamacpp.sh hip`. Run it with `-lm dio`, and don't set
  `HSA_FORCE_FINE_GRAIN_PCIE=1` on RK3588, because the board's PCIe isn't coherent.

## Acknowledgments & upstream references

This project combines upstream APIs/specifications with local integration work.
The following projects and researchers are credited as references or
dependencies; this list does **not** imply that their code is copied into this
repository or that they validated the Orange Pi 5 Plus + MI50 combination.

- **ARM PCIe / eGPU work:** D. Scott Phillips and Ampere Computing for the
  original Altra alignment-fixup / PCIe erratum work; Mario Bălănică for
  `arm-pcie-gpu-patches` and its RK3588 + Radeon RX 580 testing; Yang Bo and
  Jeff Geerling for Raspberry Pi ARM64 TTM coherency work; Joshua Warren for
  related Apple Silicon non-coherent GTT work; and Interfacing Linux for its
  RK3588 AMD eGPU report. See [patch provenance](docs/PATCH-PROVENANCE.md).
- **MI50 hardware references:** `evilJazz`'s community VBIOS comparison,
  including its credit to **Merom Green** for `V420.rom`; and
  `nullkalahar/mi50-rocm7` for community notes and gfx906 rocBLAS/Tensile
  recovery experience. These are reports, not AMD qualification.
- **ROCm / GPU ABI references:** AMD ROCm / ROCR-Runtime, LLVM's AMDGPU
  documentation and relocation definitions, Linux AMDGPU GFX9 / Vega20 SDMA
  definitions, and the public `libdrm_amdgpu` API. The experimental HSA shim
  re-declares only a partial ABI subset; it does not vendor the ROCR headers.
- **ML build dependencies:** PyTorch and bitsandbytes Foundation for their
  upstream source/build systems; ROCm component repositories (including
  rocBLAS, hipBLAS, MIOpen and their dependencies) for the actual libraries.
  This project uses **MIOpen**, not MIVision.
- **Operational community notes:** Raffaele Spezia's MI50 inference guide for
  its anecdotal graceful-shutdown / SDMA troubleshooting suggestions. We treat
  them as leads to test, not established root causes.
- **Prior research review:** Gemini Hydrogen supplied an earlier attribution
  lead list. Its claims were checked against repository contents and public
  source material; corrections and scope limits are recorded in the provenance
  guide.

The repository currently has no top-level `LICENSE` or `NOTICE` declaring a
project-wide license. These acknowledgments do not grant licenses to any
third-party materials; see the relevant upstream projects for their terms.

## Repo layout

| Path | What it is |
| --- | --- |
| `scripts/check-mi50.sh` | Read-only diagnostic for each layer (PCIe, BAR, driver, KFD, Vulkan, ROCm) |
| `scripts/build-llamacpp.sh` | Builds llama.cpp, or the gfx906-tuned mx-llama.cpp fork (`LLAMA_FORK=mx`), with the `vulkan` or `hip` backend |
| `scripts/arm-cpu.sh` | What the ARM cores can execute: portable build flags, thread pinning, and a check that a build doesn't use missing instructions |
| `scripts/cpu-threads-bench.sh` | Times llama.cpp with the fast cores, every core, and a longer thread spin, so the thread setup is measured rather than assumed |
| `scripts/gpu-parity.sh` | Compares every operation on the GPU with the CPU (llama.cpp's `test-backend-ops`): catches stale reads from non-coherent PCIe |
| `scripts/build-rocm-aarch64.sh` | Native ARM64 build of a minimal ROCm 6.3.3 for gfx906; no ROCm source patches applied |
| `scripts/build-rocm-arm64-cross.sh` | Experimental x86_64-to-AArch64 cross-build; applies the separate downstream patch series |
| `scripts/rocm-env.sh` | Environment for the self-built ROCm (includes the non-coherent-host setting) |
| `patches/0001-drm-amdgpu-…` | Experimental amdgpu patch: write-combined GTT on non-coherent hosts |
| `patches/0001-rocminfo-…` through `0011-…` | Cross-build-specific ROCm source patches; see provenance ledger |
| `docs/PATCH-PROVENANCE.md` | Patch origins, introducing commits, credits, external references, and test status |
| `armbian/extensions/mi50-amdgpu.sh` | Armbian build extension that enables amdgpu + KFD (stock Armbian kernels have neither) |
| `tests/test-check-mi50.sh` | Runs `check-mi50.sh` against six simulated systems (no hardware needed) |
| `tests/hip-smoke.hip` | Error-checking HIP test: verifies 1 Mi values round-trip through the GPU |
| `TESTING.md` | What has been tested, how, and what still needs the real card |
| `docs/BLUEPRINT-REVIEW.md` | What in the original blueprint is wrong, and why |
| `docs/HARDWARE.md` | Adapter, power, cooling, BAR space |
| `docs/KERNEL.md` | Kernel config, firmware, boot parameters, coherency |
| `docs/ROCM.md` | Building ROCm on aarch64 and troubleshooting it |
| `docs/PROXMOX.md` | Proxmox: official arm64 vs community port, patched kernel, LXC GPU sharing |
