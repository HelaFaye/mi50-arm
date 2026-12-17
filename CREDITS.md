# Credits and third-party material

This repository builds on other people's work. Where it carries or adapts their
material, the license is listed. **The repository itself has no LICENSE file
yet**, so by default nobody else may reuse its own code; pick one (see the end).

## Code and patches carried here

| Item in this repo | Upstream | License | Notes |
| --- | --- | --- | --- |
| `patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch` | Linux `drivers/gpu/drm/amd/amdgpu` | GPL-2.0-only | Downstream kernel patch. The placeholder patch author and missing DCO sign-off remain unresolved; see `docs/PATCH-PROVENANCE.md`. |
| `patches/rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch` | Linux Rockchip DRM / Armbian patch stack | GPL-2.0-only | Narrow correction for the pinned Linux 6.18.67 patch series. |
| `armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch` | Armbian build framework | GPL-2.0 | Modifies Armbian's framework source. |
| `patches/0001-rocminfo-cross-system-processor.patch` | ROCm `rocminfo` 6.3.3 | NCSA | Preserve the exact upstream `License.txt`. |
| `patches/0002-rocr-runtime-aarch64-intrinsics.patch` | ROCm ROCR Runtime 6.3.3 | NCSA | Preserve the exact upstream `LICENSE.txt`. |
| `patches/0003-device-libs-cmake4-cmp0053.patch` | ROCm Device Libraries 6.3.3 | NCSA | Modifies `amd/device-libs/cmake/OCL.cmake`; this is not a generic LLVM patch. |
| `patches/0004-comgr-cross-host-tools.patch` | AMD Comgr 6.3.3 | Pinned text: MIT-style permissive grant plus AMD non-endorsement condition; current component matrix labels Comgr NCSA | Preserve `amd/comgr/LICENSE.txt` verbatim at the pinned `llvm-project` revision. The pinned text and current matrix are not an obvious one-to-one match; do not normalize to MIT or NCSA SPDX without upstream clarification. |
| `patches/0005-clr-cross-host-tools-and-hip-config.patch` | AMD CLR 6.3.3 (`hipamd`) | MIT | Preserve `hipamd/LICENSE.txt`. |
| `patches/0006-hip-lang-config-cross-target.patch` | AMD HIP 6.3.3 | MIT | Preserve HIP's exact `LICENSE.txt`. |
| `patches/0007-clr-aarch64-memory-barriers.patch` | AMD CLR 6.3.3 (`hipamd` and ROCclr) | MIT | Preserve `hipamd/LICENSE.txt` and `rocclr/LICENSE.txt`. |
| `patches/0010-clr-hip-version-script-combined.patch` | AMD CLR 6.3.3 HIP export map | MIT | Keep exact component provenance and notices. |
| `patches/0011-clr-hip-graph-api-forwarders.patch` | AMD CLR 6.3.3 HIP table interface | MIT | Keep exact component provenance and notices. |
| `patches/0001-bitsandbytes-disable-hipblaslt-gfx906.patch` | bitsandbytes at the exact build-script pin | MIT | Build script pins `f81c74f4496f16fe98a8939ceb50accd77c16e1c`; the `LICENSE` at that revision is MIT. |

The exact ROCm 6.3.3 component commit IDs and license-file paths are recorded in [`THIRD_PARTY_INVENTORY.md`](THIRD_PARTY_INVENTORY.md). ROCm must not be described as one blanket license.

## Projects relied on or learned from

- **edk2-rk3588** (Mario Bălănică and contributors) — UEFI firmware, its ACPI PCIe tables (`_CCA 0`, no `_DSM`, 768 MiB window) are analysed in `docs/HARDWARE.md` and `docs/PROXMOX.md`.
- **Llaminar** ([github.com/Llaminar/llaminar](https://github.com/Llaminar/llaminar)) — `scripts/arm-cpu.sh`, `scripts/cpu-threads-bench.sh` and `scripts/gpu-parity.sh` follow ideas from its native ARM port (credited in those files and `docs/HOST-CPU.md`). No Llaminar source files are included here.
- **mx-llama.cpp** ([github.com/mxxm-t/mx-llama.cpp](https://github.com/mxxm-t/mx-llama.cpp)) and **llama.cpp** (ggml-org) — built by `scripts/build-llamacpp.sh`, not vendored.
- **ROCm** (AMD), **TheRock**, **Mesa RADV**, **Linux amdgpu/amdkfd**, **Armbian build**, **Proxmox VE / pve-kernel / pve-container**, **Debian and Ubuntu ROCm packaging teams** — sources read to verify the claims in `docs/`.
- **Raspberry Pi 5 AMD GPU community work** — the same class of non-coherent-PCIe problem; cited as background in `docs/KERNEL.md`. (Name the specific authors here if you rely on their branches.)

## Choosing a license for this repo

Use Apache-2.0 for original project-authored diagnostics, scripts, build orchestration, tests and documentation only after contributor/rights clearance. This is a proposed scope, not an effective root license. The Linux/Armbian-derived patches retain GPL terms; each ROCm component patch retains the corresponding exact component license; bitsandbytes remains MIT. Do not apply one repository-wide license expression to the patch directory.

The detailed source/revision/license mapping is in [THIRD_PARTY_INVENTORY.md](THIRD_PARTY_INVENTORY.md). The original kernel patch author/sign-off issue is recorded in [docs/PATCH-PROVENANCE.md](docs/PATCH-PROVENANCE.md).
