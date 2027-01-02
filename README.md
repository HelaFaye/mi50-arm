# MI50 on ARM64: running LLMs on an AMD Instinct MI50 32GB from an RK3588 board

This repo has notes, scripts and experimental kernel/ROCm integration work for running LLM
inference (llama.cpp) on an **AMD Instinct MI50 (Vega 20, gfx906)** attached to an
**ARM64** host. The main target is an **Orange Pi 5 Plus (RK3588)** with the card
on an M.2 to OCuLink adapter. Most of it also applies to other aarch64 hosts.

> **Status: first physical OPi5Plus + MI50 enumeration boot completed; GPU initialization is not yet qualified.** The GPU enumerates behind a PCIe switch, with the RK3588 uplink at Gen3 x4. The first boot exposed an unassigned 16 GiB BAR0 and 2 MiB BAR2; AMDGPU did not reach its initialization-complete marker. The next diagnostic image automatically records the BAR/VBIOS/VF/MMIO evidence. See [TESTING.md](TESTING.md) for observed results and remaining qualification gates.

## Shared local builder and cross-distribution reuse

The MI50 platform repository owns the canonical build-host contract for MI50
bring-up and downstream Carbide/VexRock image builds. Armbian source/package
downloads and the verified active Docker/containerd image store may be shared;
mutable Armbian worktrees, product customizers, component attestations, image
outputs, manifests and release evidence remain isolated. Reuse is permitted
only when immutable source pins, patch/configuration hashes, target ABI and
artifact SHA-256 match. A directory name is not proof that Docker is using it:
the active containerd process selected by dockerd must be inspected and its
canonical root must match the requested external root. See
[docs/SHARED-BUILDER.md](docs/SHARED-BUILDER.md).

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
   and stock amdgpu assumes it is. This is the same class of problem people hit
   with GPUs on the Raspberry Pi 5. Stock Armbian kernels also don't build
   amdgpu at all. [docs/KERNEL.md](docs/KERNEL.md) covers the Armbian build
   extension, the firmware, and an experimental patch. For ROCm, the patch
   must be paired with `HSA_USERPTR_FOR_PAGED_MEM=0`.
4. **Get Vulkan working first.** llama.cpp's Vulkan backend runs on Mesa RADV,
   which supports gfx906 and ships as an arm64 package. It needs no ROCm at all.
   If Vulkan works, the kernel side is healthy.
5. **Build ROCm only if you want it.** AMD ships no aarch64 ROCm packages, so
   `scripts/build-rocm-aarch64.sh` builds a minimal ROCm 6.3.3 for gfx906 from
   source: compiler, runtime, HIP, rocBLAS and hipBLAS. A native AArch64 build
   applies the required compatibility patches automatically: `0002` for
   ROCR-Runtime's unguarded x86 intrinsics, `0007` for CLR's x86 memory
   barriers, and `0003` for the CMake 4 policy change. The GPU code target is
   gfx906; the host-side compiler and runtime are built for the machine running
   the script. Run it on an AArch64 host to install an AArch64 ROCm stack. The
   separate x86_64-to-AArch64 cross-build is experimental. See
   [docs/ROCM.md](docs/ROCM.md) for the patch and cross-build details.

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

## Repo layout

| Path | What it is |
| --- | --- |
| `scripts/check-mi50.sh` | Read-only diagnostic for each layer (PCIe, BAR, driver, KFD, Vulkan, ROCm) |
| `scripts/build-llamacpp.sh` | Builds llama.cpp, or the gfx906-tuned mx-llama.cpp fork (`LLAMA_FORK=mx`), with the `vulkan` or `hip` backend |
| `scripts/arm-cpu.sh` | What the ARM cores can execute: portable build flags, thread pinning, and a check that a build doesn't use missing instructions |
| `scripts/cpu-threads-bench.sh` | Times llama.cpp with the fast cores, every core, and a longer thread spin, so the thread setup is measured rather than assumed |
| `scripts/gpu-parity.sh` | Compares every operation on the GPU with the CPU (llama.cpp's `test-backend-ops`): catches stale reads from non-coherent PCIe |
| `scripts/build-rocm-aarch64.sh` | Builds a minimal ROCm 6.3.3 for gfx906 from source; can resume from any stage |
| `scripts/build-rocm-arm64-cross.sh` | Experimental x86-64-to-AArch64 cross-build of the core ROCm/HIP runtime for the Resolute image path; not physical GPU qualification |
| `scripts/build-therock-arm64-gfx906.sh` | Separate, manual native ARM64 TheRock 10.3.0 gfx906 core build; never writes to the production ROCm prefix |
| `experiments/therock/` | Immutable TheRock source pin, upstream capability audit, feature allowlist, build procedure, and migration gates |
| `docs/PATCH-PROVENANCE.md` | Project patch sources, authorship, upstream references, and validation limits |
| `scripts/run-mi50-resolute-image-local.sh` | Local-first Resolute Orange Pi 5 Plus core-image builder with resource preflight, rootfs audit, hashes and alpha manifest |
| `scripts/run-mi50-headless-bringup-local.sh` | Pulls an exact source snapshot, gates on passing free-CI evidence, then builds/audits the headless kernel, RK3588 boot chain, firmware and image locally |
| `scripts/verify-mi50-headless-ci-evidence.py` | Verifies exact-commit standard CI jobs and writes the provenance record included in the headless image manifest |
| `scripts/rocm-env.sh` | Environment for the self-built ROCm (includes the non-coherent-host setting) |
| `patches/0001-…` | Experimental amdgpu patch: write-combined GTT on non-coherent hosts |
| `armbian/extensions/mi50-amdgpu.sh` | Armbian build extension that enables amdgpu + KFD (stock Armbian kernels have neither) |
| `scripts/tune-rk3588-pcie.sh` | Conservative, dry-run-first host tuning; discovers the highest-capacity online CPU and only targets amdgpu-labelled IRQs; leaves MRRS/MPS and zram unchanged |
| `tests/test-tune-rk3588-pcie.sh` | Simulates RK3588 CPU capacities, IRQ labels and KSM sysfs; verifies dry-run non-mutation and fixture write protection |
| `tests/test-check-mi50.sh` | Runs `check-mi50.sh` against six simulated systems (no hardware needed) |
| `tests/hip-smoke.hip` | Error-checking HIP test: verifies 1 Mi values round-trip through the GPU |
| `docs/HARDWARE-TESTS.md` | Ordered test commands for the real board, with pass criteria and what to send back |
| `docs/PYTORCH-ARM64.md` | What prebuilt arm64 ROCm/PyTorch exists (Debian, Ubuntu, TheRock) and its gfx906 coverage |
| `scripts/fetch-arm-pcie-gpu-patches.sh` | Copies Mario Bălănică's pinned arm-pcie-gpu-patches (the established RK3588 GPU kernel fix) into a patch dir |
| `CREDITS.md` | Third-party material, licenses, and the missing repo LICENSE |
| `TESTING.md` | What has been tested, how, and what still needs the real card |
| `docs/BLUEPRINT-REVIEW.md` | What in the original blueprint is wrong, and why |
| `docs/HARDWARE.md` | Adapter, power, cooling, BAR space |
| `docs/KERNEL.md` | Kernel config, firmware, boot parameters, coherency |
| `docs/ROCM.md` | Building ROCm on aarch64 and troubleshooting it |
| `docs/PROXMOX.md` | Proxmox: official arm64 vs community port, patched kernel, LXC GPU sharing |


## Platform package releases

The platform is being prepared for distribution as signed ARM64 Debian
packages, independently of bootable images. The intended primary package
channel is a first-party APT archive for Debian- and Ubuntu-based Armbian
systems. An Ubuntu Launchpad PPA is an optional source-package build route,
not a destination for uploading existing Armbian-built binary packages.

The package archive is not deployed yet; there is no usable public MI50 APT
source or installation command at this stage. The release plan covers package
ownership, provenance, testing, Armbian integration and publication gates:
[docs/MI50-PACKAGE-RELEASE-PLAN.md](docs/MI50-PACKAGE-RELEASE-PLAN.md).

## Downstream distributions

The shared platform image can accept an optional, separately pinned downstream
distribution customizer. This is the intended integration point for VexRock:
the MI50 core remains the sole owner of kernel, AMDGPU/KFD, PCIe coherency,
firmware and ROCm/HIP; VexRock adds its gaming desktop and user-space runtime
layer. The hook is validated against a clean downstream Git commit and
SHA-256, runs after the core image customizer, and is recorded in the image
manifest. See [the downstream image-layer contract](docs/MI50-IMAGE-CI.md#optional-downstream-distribution-layer).

No downstream hook is included by default. With no `MI50_DOWNSTREAM_*`
variables, this repository continues to build the core-only platform image.
The downstream distribution must provide and review its own customizer; this
contract does not itself install FEX, Wine/Proton, VKD3D-Proton, or a game.

## Build the Resolute Orange Pi 5 Plus base image

The maintained local-first build path is documented in
[docs/MI50-IMAGE-CI.md](docs/MI50-IMAGE-CI.md). It builds the ARM64 ROCm/HIP
core prefix, assembles the Resolute KDE image through Armbian's supported
Docker build path, audits the target root filesystem, and stages checksums
and a release manifest.

On an x86-64 Linux build host, run the preflight before starting work:

```bash
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  ./scripts/run-mi50-resolute-image-local.sh all --check-only
```

When it passes, run the build:

```bash
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  ./scripts/run-mi50-resolute-image-local.sh all
```

The full build needs at least 24 GiB RAM and 120 GiB free persistent storage;
Docker's data root also needs 50 GiB free when it is on a separate filesystem.
This produces a **core platform image**, not yet a complete Carbide release:
it includes the MI50 platform integration and core ROCm/HIP runtime, but not
the Carbide inference engine or OmniCortex Studio. The first audited image is
an alpha pre-release (70/100) with physical board and GPU gates explicitly
marked untested. See [docs/RELEASE-READINESS.md](docs/RELEASE-READINESS.md).


## Build the headless Orange Pi 5 Plus bring-up image

The headless diagnostic image excludes ROCm userspace and is built locally;
it does not require a persistent GitHub Actions runner. The one-shot launcher
fetches the selected `mi50-arm` branch (default `main`), reads the committed
immutable source pins, verifies the required standard-CI jobs for that exact
commit, then runs the four Armbian build/audit stages locally. It records the
CI run and required job IDs in the image manifest. The current free-CI
workflows do not upload reusable kernel/image binaries, so CI results are
reused as validation evidence rather than pretending a compile-test object is
a complete Armbian kernel package.

Download the launcher and preflight:

```bash
curl -fsSLo run-mi50-headless-bringup-local.sh \
  https://raw.githubusercontent.com/HelaFaye/mi50-arm/main/scripts/run-mi50-headless-bringup-local.sh

MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  bash ./run-mi50-headless-bringup-local.sh --check-only
```

Run the build after preflight passes:

```bash
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  bash ./run-mi50-headless-bringup-local.sh
```

The host needs Linux x86-64, 24 GiB RAM, at least 120 GiB free builder storage,
Docker storage capacity, and sudo access for the temporary loop-mounted
Armbian workspace. Arch Linux is supported via Armbian's Debian Trixie Docker
build path. The image and audit outputs remain local; there is no release or
external upload step. See [docs/MI50-IMAGE-CI.md](docs/MI50-IMAGE-CI.md).

## Experimental native ARM64 TheRock track

TheRock 10.3.0 is evaluated in a separate, pinned ARM64/gfx906 experiment,
merged in PR [#10](https://github.com/HelaFaye/mi50-arm/pull/10) at
[`c45306f`](https://github.com/HelaFaye/mi50-arm/commit/c45306f63cab68b2b09ef789f3333641fde55dc7).
Exact-head standard CI [49094953971](https://github.com/HelaFaye/mi50-arm/actions/runs/49094953971),
gfx906 compile/HSACO/bitsandbytes [49094953950](https://github.com/HelaFaye/mi50-arm/actions/runs/49094953950),
and TheRock source audit [49094953897](https://github.com/HelaFaye/mi50-arm/actions/runs/49094953897)
all passed. The physical MI50 job was skipped, and the native TheRock build has
not been performed. This experiment does not replace the ROCm 6.3.3 production
baseline or enter the Resolute image.
The PR/main source-audit workflow checks the pinned upstream metadata. The
native build is manual-only and requires a dedicated Ubuntu 24.04 AArch64
runner with at least 240 GiB free on a separate persistent filesystem. Its
artifacts remain in an isolated builder root. See
[the experiment plan](experiments/therock/README.md) and
[ROCm build/status notes](docs/ROCM.md).

The HSA declarations in the separate gfx906 DRM/PM4 experiment are a limited,
project-authored ABI subset. The corrected status constants, queue type width,
packet layout, and kernel descriptor offsets now have compile-time assertions
and deterministic source regression checks against the pinned public ROCR 6.3.3
headers. This does not make the shim a drop-in ROCR runtime or hardware-tested.
