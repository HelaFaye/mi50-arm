# PyTorch with ROCm on ARM64 for gfx906: what exists

Research done in the December 2026 audit, from primary sources (package
indexes, the packages' own binaries, AMD source trees). Summary: **you can
build your own aarch64 ROCm PyTorch, others have done the hard parts, but no
prebuilt package targets gfx906 on arm64.**

## Prebuilt packages

| Source | arm64 ROCm stack | gfx906? | ROCm PyTorch |
| --- | --- | --- | --- |
| AMD (repo.radeon.com, PyTorch wheels) | none | — | x86-64 only |
| TheRock (AMD's new build system) | build system knows `aarch64` as a host; gfx906 is a target family (minus hipBLASLt, hipSPARSELt, CK, rocWMMA, hipTensor) | yes, as a build target | gfx906 is a nightly *build-only* family (no hardware tests); its Windows PyTorch build is disabled (TheRock issue #1927); no aarch64 release found |
| Debian trixie (stable), arm64 | HIP 5.7, rocBLAS 5.5, HSA runtime 6.1 | — (old) | no |
| Debian sid, arm64 | HIP 6.4.3, rocBLAS 6.4.4, MIOpen 6.4.3, hipBLASLt 7.2.4, rocSPARSE/rocFFT/rocSOLVER/RCCL… | **yes**: `librocblas4` 6.4.4 contains 140 gfx906 kernel files | no (`python3-torch` is CPU-only) |
| Ubuntu 26.04 "Resolute", arm64 (universe) | ROCm 7.1 (`libamdhip64-7`, `librocblas5`, MIOpen, rocm-smi…) | **no**: rocBLAS 7.1 targets gfx908/90a/942/1030/1100/1101/1151/1200/1201 | **`python3-torch-rocm` 2.9.1 for arm64 exists**, but its 213 GPU code bundles target gfx908/90a/942/1030/1151/1200/1201 only |

So: Ubuntu proves an aarch64 ROCm PyTorch builds and packages, and Debian sid
proves gfx906 math libraries build for arm64. Neither combines the two.

## Practical routes, in order of effort

1. **Rebuild Ubuntu's `pytorch-rocm` source package for gfx906 only**, on the
   board, against a gfx906-capable ROCm. Ubuntu's arm64 ROCm 7.1 rocBLAS lacks
   gfx906, so the math libraries need rebuilding too (or use Debian sid's 6.4
   stack, which has gfx906, with a matching PyTorch source). Untested here.
2. **This repo's route** (`scripts/build-rocm-math-and-torch.sh`): ROCm 6.3.3
   from source plus PyTorch 2.5.1 with `PYTORCH_ROCM_ARCH=gfx906`. Hours of
   build time on RK3588; the audit fixed a rocBLAS/hipBLASLt configure blocker
   in it. Untested on hardware.
3. **TheRock** with `-DTHEROCK_AMDGPU_FAMILIES=gfx906-dgpu` on an aarch64 host
   (see the `experiment/therock-arm64-gfx906` branch). TheRock treats gfx906 as
   a build-only family with no hardware testing, so expect gaps.

## The RK3588 caveat applies to all of them

A ROCm PyTorch talks to the GPU through `/dev/kfd` and ROCR, so on RK3588 it
needs the same kernel work as everything else ([KERNEL.md](KERNEL.md)) plus
`HSA_USERPTR_FOR_PAGED_MEM=0`. PCIe atomics are **not** a blocker for gfx906
(KFD only requires them for gfx10.1.1 and newer).

## Claims checked and found wrong

Some write-ups say gfx906 was "stripped from ROCm after 6.3", that PyTorch
ROCm needs PCIe atomics on gfx906, or that bitsandbytes' loader refuses
aarch64. Against source: rocBLAS has the same 130 gfx906 Tensile files at
6.3.3, 6.4.0 and 7.0.0; `kfd_device.c` sets `needs_pci_atomics` only for GC ≥
10.1.1 (Vega 20 is 9.4.0); the pinned bitsandbytes' `cextension.py` chooses its
library by ROCm version (`libbitsandbytes_rocm63.so`) with no architecture
check.
