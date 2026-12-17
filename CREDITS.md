# Credits and third-party material

This repository builds on other people's work. Where it carries or adapts their
material, the license is listed. **The repository itself has no LICENSE file
yet**, so by default nobody else may reuse its own code; pick one (see the end).

## Code and patches carried here

| Item in this repo | Upstream | License | Notes |
| --- | --- | --- | --- |
| `patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch` | modifies Linux `drivers/gpu/drm/amd/amdgpu` | GPL-2.0 (as part of the kernel) | Independent, narrower take on the idea in Mario Bălănică's `drm: Force write-combined mappings for DMA` (below), which predates it. Needs a real author and `Signed-off-by:` (DCO) before it can go upstream. |
| `patches/0002`, `0007` (ROCR/CLR aarch64 intrinsics) | ROCm ROCR-Runtime, CLR | ROCR: NCSA/MIT-style; CLR: MIT | Modify AMD sources; keep the upstream license when redistributing patched trees. |
| `patches/0001-rocminfo-*`, `0003`–`0006`, `0010`, `0011` | ROCm rocminfo, llvm-project (amd/*), CLR, HIP | NCSA / Apache-2.0 with LLVM exception / MIT | Cross-build and ABI fixes. |
| `patches/0001-bitsandbytes-disable-hipblaslt-gfx906.patch` | bitsandbytes | MIT | |
| `scripts/fetch-arm-pcie-gpu-patches.sh` (fetches, doesn't vendor) | [mariobalanica/arm-pcie-gpu-patches](https://github.com/mariobalanica/arm-pcie-gpu-patches) | GPL-2.0 | By Mario Bălănică, based on Ampere's [Altra PCIe erratum patches](https://github.com/AmpereComputing/linux-ampere-altra-erratum-pcie-65). The established kernel fix for AMD GPUs on RK3588. |
| `experiments/gfx906/*` | register offsets and packet encodings from Linux `gc_9_0_offset.h`, `gc_9_0_sh_mask.h`, `soc15d.h`, `gfx_v9_0.c`; scratch descriptor values from ROCR 6.3.3 `amd_aql_queue.cpp`; HSA API constants from the HSA runtime API | facts/interface values, not copied code | The shim reimplements the HSA API; it does not include AMD's headers. |

## Projects relied on or learned from

- **edk2-rk3588** (Mario Bălănică and contributors) — UEFI firmware, its ACPI PCIe tables (`_CCA 0`, no `_DSM`, 768 MiB window) are analysed in `docs/HARDWARE.md` and `docs/PROXMOX.md`.
- **Llaminar** ([github.com/Llaminar/llaminar](https://github.com/Llaminar/llaminar)) — `scripts/arm-cpu.sh`, `scripts/cpu-threads-bench.sh` and `scripts/gpu-parity.sh` follow ideas from its native ARM port (credited in those files and `docs/HOST-CPU.md`). No Llaminar source files are included here.
- **mx-llama.cpp** ([github.com/mxxm-t/mx-llama.cpp](https://github.com/mxxm-t/mx-llama.cpp)) and **llama.cpp** (ggml-org) — built by `scripts/build-llamacpp.sh`, not vendored.
- **ROCm** (AMD), **TheRock**, **Mesa RADV**, **Linux amdgpu/amdkfd**, **Armbian build**, **Proxmox VE / pve-kernel / pve-container**, **Debian and Ubuntu ROCm packaging teams** — sources read to verify the claims in `docs/`.
- **Raspberry Pi 5 AMD GPU community work** — the same class of non-coherent-PCIe problem; cited as background in `docs/KERNEL.md`. (Name the specific authors here if you rely on their branches.)

## Choosing a license for this repo

Use Apache-2.0 for original project-authored diagnostics, scripts, build orchestration, tests and documentation only after contributor/rights clearance. This is a proposed scope, not an effective root license. The Linux/Armbian-derived patches retain GPL terms; each ROCm component patch retains the corresponding exact component license; bitsandbytes remains MIT. Do not apply one repository-wide license expression to the patch directory.

The detailed source/revision/license mapping is in [THIRD_PARTY_INVENTORY.md](THIRD_PARTY_INVENTORY.md). The original kernel patch author/sign-off issue is recorded in [docs/PATCH-PROVENANCE.md](docs/PATCH-PROVENANCE.md).
