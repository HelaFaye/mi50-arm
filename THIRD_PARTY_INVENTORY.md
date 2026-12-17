# MI50 ARM64 source and license inventory

**Review date:** 2026-12-17  
**Reviewed baseline:** `main@3869a6106d3466869259ff412a6222e9d4725e0f`  
**Purpose:** source/patch provenance map; not a complete installed-prefix SBOM or binary notice bundle.

## Project license recommendation

Use **Apache-2.0** for verified MI50-project-authored diagnostic scripts, build orchestration, tests, original examples and documentation. The recommendation applies only to files whose authorship and rights are cleared. It does not relicense kernel/Armbian/ROCm patches, third-party components, generated binaries or fetched firmware.

There is no root `LICENSE` at the reviewed baseline. Do not add bulk SPDX headers or `.reuse/dep5` until the contributor/rights review and path-by-path classification are completed.

## Local patch map

| Local path | Modified/source component | Exact source / pin | Applicable license treatment |
|---|---|---|---|
| `patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch` | Linux `drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c` | Linux kernel source; applied to selected Armbian kernel | GPL-2.0-only kernel-derived patch. Do not mark Apache-2.0. Patch header still uses a placeholder identity; see authorship blocker below. |
| `patches/rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch` | Linux Rockchip DRM / Armbian RK3588 patch stack | Linux 6.18.67 and the pinned Armbian HDMI patch series | GPL-2.0-only kernel-derived patch. Keep its narrow applicability note. |
| `armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch` | Armbian build framework `lib/functions/host/mountpoints.sh` | Armbian build framework source | GPL-2.0; it modifies Armbian framework code. |
| `patches/0001-rocminfo-cross-system-processor.patch` | ROCm `rocminfo` | `ROCm/rocminfo@245f5e7d21f7a49c89a2ff304eaa80131c33dbf9` (`rocm-6.3.3`) | NCSA; exact source `License.txt`. |
| `patches/0002-rocr-runtime-aarch64-intrinsics.patch` | ROCm ROCR Runtime | `ROCm/ROCR-Runtime@637eaec61186cc1f73480d99095ac4a3b2597242` (`rocm-6.3.3`) | NCSA; exact source `LICENSE.txt`. |
| `patches/0003-device-libs-cmake4-cmp0053.patch` | ROCm Device Libraries `amd/device-libs/cmake/OCL.cmake` | `ROCm/llvm-project@e5bf7e55c91490b07c49d8960fa7983d864936c4` (`rocm-6.3.3`) | NCSA; exact `amd/device-libs/LICENSE.TXT`. |
| `patches/0004-comgr-cross-host-tools.patch` | AMD Comgr `amd/comgr/**` | Same `ROCm/llvm-project@e5bf7e55c91490b07c49d8960fa7983d864936c4` | Preserve exact `amd/comgr/LICENSE.txt`. At this pinned 6.3.3 revision, its text contains a MIT-style permissive grant plus an AMD non-endorsement condition; AMD's current component index classifies Comgr as NCSA. Because the pinned text and current matrix are not an obvious one-to-one match, do not normalize to either SPDX expression without upstream clarification. |
| `patches/0005-clr-cross-host-tools-and-hip-config.patch` | CLR `hipamd/**` | `ROCm/clr@a9a80e791da96df2abca177321d11a0af5f1064a` (`rocm-6.3.3`) | MIT; exact `hipamd/LICENSE.txt`. |
| `patches/0006-hip-lang-config-cross-target.patch` | HIP language package | `ROCm/HIP@4f263b6e90770c55c694af6beb0924db084b952f` (`rocm-6.3.3`) | MIT; exact `LICENSE.txt`. |
| `patches/0007-clr-aarch64-memory-barriers.patch` | CLR `hipamd/**` and ROCclr | `ROCm/clr@a9a80e791da96df2abca177321d11a0af5f1064a` (`rocm-6.3.3`) | MIT; component license files at `hipamd/LICENSE.txt` and `rocclr/LICENSE.txt`. |
| `patches/0010-clr-hip-version-script-combined.patch` | CLR HIP export map / interface | Same CLR commit | MIT; retain both HIP/CLR interface provenance. |
| `patches/0011-clr-hip-graph-api-forwarders.patch` | CLR HIP table interface / forwarders | Same CLR commit | MIT; retain upstream notices. |
| `patches/0001-bitsandbytes-disable-hipblaslt-gfx906.patch` | bitsandbytes HIP backend | `bitsandbytes@f81c74f4496f16fe98a8939ceb50accd77c16e1c` | MIT; exact pinned `LICENSE`. |

The ROCm source commits above were resolved from the `rocm-6.3.3` tags. Component license files were fetched from those exact commits. ROCm is not under one blanket license: preserve each component's own license and nested third-party notices.

## Build-time source inputs and research lineage

| Source | Pin / reference | License | Local use |
|---|---|---|---|
| [ROCm/TheRock](https://github.com/ROCm/TheRock) | `b5dc19e3c7ac260a5f179ac2b68b87951ec5bf14`, version 10.3.0 | Top-level TheRock repository declares MIT; its components retain their individual licenses | Separate optional native ARM64 gfx906 experiment; its source/component closure is not one MIT work. |
| [mariobalanica/arm-pcie-gpu-patches](https://github.com/mariobalanica/arm-pcie-gpu-patches) | Fetched by `scripts/fetch-arm-pcie-gpu-patches.sh`; do not assume current main is immutable | GPL-2.0 | External prior art/fetched patch source; not represented as vendored at this baseline. Pin exact revision and retain GPL notice if a fetched patch is included in a build. |
| [ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp) | `scripts/build-llamacpp.sh` defaults to `master`; `LLAMA_REF` can override | MIT; nested dependencies may differ | Build input; current default is not immutable. Release builds must supply and record an exact commit. |
| [mxxm-t/mx-llama.cpp](https://github.com/mxxm-t/mx-llama.cpp) | `LLAMA_FORK=mx`; `LLAMA_REF` defaults to `master` | MIT at upstream fork level; nested components still need review | Build input; not pinned by the default script. Do not include in a release without explicit immutable revision. |
| Armbian build framework | Framework commit supplied by each image build; inspect actual selected revision | GPL-2.0 | Build input and patch target; retain framework LICENSE and patch provenance. |
| Proxmox VE / Debian / Ubuntu packages | Exact versions vary by build and package map | Per source/package | Keep package-level copyright/license metadata; never infer a common project license. |

The native ROCm script uses the `rocm-6.3.3` component tags. The experimental TheRock path is separate. The scripts' build tags and local patch set do not authorize relicensing vendor components.

## Authorship and DCO blocker

The current AMDGPU patch file and Rockchip HDMI patch file contain:

`From: mi50-arm <noreply@example.invalid>`

The patch-provenance history records the original kernel patch commit as authored/committed by `claude` and its commit message credits Claude Opus 5.5 as co-author. This is useful provenance, but it is not a valid maintainer identity or DCO sign-off. Do not invent a human author or `Signed-off-by`; obtain the maintainer's intended attribution and explicit sign-off before upstream submission or final patch-header normalization.

The other ROCm cross-build patches are recorded as HelaFaye-authored in Git history. Keep their exact upstream component license files with any distributed patched source. Verify the full history and any outside contributions before making a root-level license grant.

## Distribution requirements

- Retain the full upstream license and notice text for each component that is redistributed.
- Preserve nested third-party license material in LLVM, Comgr, rocBLAS, hipBLAS, bitsandbytes, llama.cpp and TheRock.
- For installed ROCm prefixes, capture the actual `/opt/rocm/share/doc/<component-name>/` license files or corresponding component paths from the selected build.
- Track proprietary/redistribution-restricted firmware, VBIOS, model weights and package artifacts separately; do not put them under the project license.
- Generate an artifact-derived SBOM and notice bundle for each image/profile. The current repository inventory is not a build SBOM.


## 2026-12-17 verification addendum — pinned ROCm license-file check

The following files were fetched from the exact source revisions already pinned above. This confirms why the inventory must retain per-component license texts rather than apply a blanket ROCm license:

| Component | Exact pinned license-file result |
|---|---|
| rocminfo `License.txt` | Opens with the University of Illinois/NCSA Open Source License. |
| ROCR Runtime `LICENSE.txt` | Opens with the University of Illinois/NCSA Open Source License. |
| ROCm Device Libraries `amd/device-libs/LICENSE.TXT` | Opens with the ROCm-Device-Libs Release License and University of Illinois/NCSA Open Source License. |
| Comgr `amd/comgr/LICENSE.txt` | Contains the permissive MIT-style grant and conditions, including AMD's non-endorsement clause; the file is not headed with an SPDX identifier. The current component matrix says NCSA, so keep both source facts visible and retain the exact pinned text pending clarification. |
| CLR `hipamd/LICENSE.txt` and `rocclr/LICENSE.txt` | Both contain MIT license text with their component-specific AMD copyright years. |
| HIP `LICENSE.txt` | Contains MIT license text with HIP's component-specific AMD copyright year. |
| bitsandbytes `LICENSE` | Opens with the MIT License and the Facebook, Inc. and affiliates copyright notice. |

This is a source-license-file check for these pinned patches, not a complete ROCm installed-prefix SBOM. Nested LLVM/ROCm dependencies, installed components and built binaries still require artifact-derived license and notice collection.


## 2026-12-17 contributor-attribution spot-check

Path-specific GitHub commit history shows AI-tool attribution in both proposed project-owned paths and upstream-derived patch work:

| Path | History observed | Recorded attribution / issue |
|---|---|---|
| `scripts/build-rocm-aarch64.sh` | Five path-history commits | All five list GitHub author `claude` and a `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` trailer. |
| `scripts/check-mi50.sh` | Eight path-history commits | Three list `claude` / Claude Opus 5.5; five list `HelaFaye`. |
| `patches/` | Nine path-history commits | Three list `claude` / Claude Opus 5.5; six list `HelaFaye`. The AMDGPU patch history includes commits `76bf23623f86f31d1686e37c9aa70f52acc044e0` and `723fc1e20a5d7ccfa65ba785e90bb6797c191e77`; the HDMI correction was introduced in `e632b2d3564bf0c7224f0ec076bf49b924c36e04`. |
| `tests/` | First 100 path-history entries | 11 list `claude` / Claude Opus 5.5; 89 list `HelaFaye`. |
| `docs/` | 54 path-history entries | 11 list `claude` / Claude Opus 5.5; 43 list `HelaFaye`. |

The ROCm build script's five recorded path-history commits being Claude-attributed is directly relevant to the proposed Apache-2.0 scope. The AMDGPU patch additionally has the already-recorded placeholder `From` identity and missing DCO sign-off. Preserve the applicable GPL/Linux provenance for kernel patches regardless of tool attribution; do not treat a project-level Apache proposal as replacing it.

A GitHub `claude` author login and a `Co-Authored-By` trailer are attribution metadata, not proof of a legal author, copyright holder, license grant, or rights assignment. Before any root Apache-2.0 grant, obtain a human maintainer/rightsholder determination for the AI-assisted scripts, tests and documentation, and separately resolve the kernel patch author's identity/sign-off. Do not invent a human author or retrospectively add a DCO sign-off.

The counts above are bounded path-history observations (including a first-100 result where noted), not a complete contributor ledger or legal clearance.
