# MI50 ARM64 source and license inventory

**Review date:** 2026-12-17  
**Reviewed baseline:** `main@924a0fec9f3bdbe1fced613cf9b24abccdb39f0b`  
**Purpose:** source/patch provenance map; not a complete installed-prefix SBOM or binary notice bundle.

## Project license recommendation

Use **Apache-2.0** for verified MI50-project-authored diagnostic scripts, build orchestration, tests, original examples and documentation. The recommendation applies only to files whose authorship and rights are cleared. It does not relicense kernel/Armbian/ROCm patches, third-party components, generated binaries or fetched firmware.

There is no root `LICENSE` at the reviewed baseline. Do not add bulk SPDX headers or `.reuse/dep5` until the contributor/rights review and path-by-path classification are completed.

## Separate license conditions — common core versus upstream components

**Current legal state:** no operative root `mi50-arm` license exists in the reviewed baseline. Apache-2.0 is a proposal only for rights-cleared, original project scripts, build orchestration, tests, examples, and documentation. It does not relicense kernel patches, Armbian, ROCm components, firmware, external build inputs, or packages.

`mi50-arm` is the common platform core consumed by Carbide and VexRock. The two distributions remain independent projects: their distro-specific packaging, image policy, UI, and application code are not automatically part of the core's license scope. OmniCortex is also a separate project.

| Material | Separate license / condition | Required handling |
|---|---|---|
| Original `mi50-arm` diagnostics, build scripts, tests, examples, and docs | **Proposed Apache-2.0**, only for paths with cleared authorship and rights | Keep the candidate scope narrow. Claude-attributed files need the applicable tool terms and human contribution assessed; attribution metadata alone does not prove ownership or assignment. |
| Linux AMDGPU and RK3588 DRM/HDMI kernel-derived patches | **GPL-2.0-only** for the reviewed kernel patch scope | Preserve kernel provenance and applicable GPL notices. Do not place these patches under the proposed Apache grant. The AMDGPU patch's placeholder author and missing DCO sign-off remain unresolved; do not invent an identity or sign-off. |
| Armbian build framework and its local patch | **GPL-2.0** at the pinned framework revision | Keep the framework license and patch relationship visible. Do not treat Armbian source as Apache-licensed project code. |
| ROCm rocminfo, ROCR Runtime, and Device Libraries | **NCSA** according to the exact pinned component license texts | Retain each component's own license and nested third-party notices; there is no single blanket ROCm license. |
| ROCm CLR, HIP, and bitsandbytes components | **MIT** according to the exact pinned component license files | Preserve copyright and license texts for each redistributed component and any nested dependencies. |
| ROCm Comgr | **Unresolved license-expression discrepancy** | The pinned `amd/comgr/LICENSE.txt` contains an MIT-style grant with an AMD non-endorsement condition, while AMD's current component index labels Comgr NCSA. Preserve the exact pinned text and do not normalize to an SPDX expression until upstream clarifies the discrepancy. |
| ROCm TheRock experiment | **MIT at TheRock repository level; component licenses remain separate** | Do not infer that the complete compiled toolchain or package closure is MIT. Inventory every selected component and nested dependency. |
| llama.cpp / mx-llama.cpp build inputs | **MIT at upstream repository level**, with nested dependency conditions; current script defaults must be pinned per release | Record the exact commit used by each build. A moving `master` reference is not a reproducible license/provenance pin. |
| ARM PCIe GPU patch source fetched externally | **GPL-2.0** for the identified upstream patch source | Pin the exact revision and retain the notice if a patch is included in a build or distribution. |
| Firmware, VBIOS, microcode, OS packages, and user-supplied assets | **Per-file vendor, package, or asset terms** | Verify redistribution permission and record hashes/notices. These are not covered by a project root license. |
| Generated ROCm prefixes, containers, and complete images | **Mixed component distribution** | Generate SBOMs and notices from the actual installed prefix/root filesystem; source inventory alone does not establish the contents or rights of a built artifact. |

### Distribution rule

The license of a source repository is not necessarily the license of every component it builds or downloads. Preserve exact pinned component license files, nested notices, firmware restrictions, and package metadata. A future Apache-2.0 grant for original `mi50-arm` files cannot supersede GPL, NCSA, MIT, vendor, or package-specific obligations.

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


## 2026-12-17 contributor-rights follow-up closeout

Documentation PR #16 merged to `main` at `ce1ab8b18967826d533b6034dd83a245361628bb`. Exact-head standard CI run [50035504834](https://github.com/HelaFaye/mi50-arm/actions/runs/50035504834) passed; gfx906 compile-check run [50035504985](https://github.com/HelaFaye/mi50-arm/actions/runs/50035504985) also passed its x86_64/aarch64 libdrm experiments, gfx906 HSACO generation and bitsandbytes HIP-backend compile. The self-hosted full ROCm/PyTorch/bitsandbytes build was skipped, so this is compile evidence, not physical MI50 runtime qualification or a rights assignment. The AI-assisted author-history findings and AMDGPU patch placeholder/DCO issue remain unresolved pending maintainer/rightsholder determination.


## 2026-12-17 AI-assisted output rights — conditional terms review

The contributor-history spot-check records Claude-attributed history across MI50 scripts, diagnostics, patches, tests and documentation. GitHub `claude` author metadata and `Co-Authored-By` trailers do not establish which tool/service was used, the account holder, the applicable contract, or copyright authorship of expressive material.

Anthropic's current [Consumer Terms of Service](https://www.anthropic.com/legal/consumer-terms) (effective 2025-10-08) govern individual Claude services, including Claude Code use through individual plans; section 4 assigns the user Anthropic's right, title and interest, if any, in Outputs, subject to compliance. Its [Commercial Terms of Service](https://www.anthropic.com/legal/commercial-terms) (effective 2025-06-17) govern API and other commercial offerings that reference them; section B says Customer owns Outputs and Anthropic assigns its right, title and interest, if any, subject to compliance. The applicable account, service path, agreement version, generation date and any marketplace/provider-specific terms have not been established for the commits recorded above.

A contractual assignment of whatever rights the provider has does not make AI-only output copyrightable and does not clear any third-party source or input. The U.S. Copyright Office's [Part 2 report on AI copyrightability](https://www.copyright.gov/newsnet/2025/1060.html) states that protection depends on sufficient human-authored expressive elements; prompts alone are insufficient, while human modification/selection/arrangement may qualify depending on the facts. Preserve the Git-history evidence, identify the actual human contributions where possible, and keep affected files unresolved for a project-wide Apache-2.0 grant until the maintainer/rightsholder and applicable terms are confirmed.


## 2026-12-17 AI output terms — service-path cross-check

Anthropic's current Legal Center lists Consumer Terms effective 2025-10-08 for individual Free/Pro/Max use (including Claude Code through those plans), Commercial Terms effective 2025-06-17 for Team/Enterprise/API use, and Service Specific Terms effective 2026-08-31. Supplemental Service Specific Terms form part of an agreement when the relevant service links to or references them and control over conflicting terms for that service. Anthropic's current Claude Code legal/compliance page further says that Claude Code used through Amazon Bedrock or Google Cloud Agent Platform is subject to the existing commercial agreement for that route unless otherwise agreed.

The GitHub `claude` author login and `Co-Authored-By` trailer do not establish which product, subscription, API, cloud marketplace, provider contract, or agreement version applied to any MI50 commit. They do not prove that the Consumer or Commercial output-rights assignment applied to those commits. Treat the assignment of Anthropic's right, title and interest, **if any**, as conditional until the relevant service path, contracting account, generation date and supplemental terms are documented. Then assess human authorship and third-party code/input separately; neither provider terms nor Git metadata supplies those findings.

Official references checked on 2026-12-17: [Anthropic Legal Center](https://www.anthropic.com/legal), [Consumer Terms](https://www.anthropic.com/legal/consumer-terms), [Commercial Terms](https://www.anthropic.com/legal/commercial-terms), [Service Specific Terms](https://www.anthropic.com/legal/service-specific-terms), and [Claude Code legal/compliance](https://code.claude.com/docs/en/legal-and-compliance). The [U.S. Copyright Office Part 2 report](https://www.copyright.gov/newsnet/2025/1060.html) separately explains the human-expression requirement for copyrightability of generative-AI outputs.


## 2026-12-17 — separate license conditions and CI closeout

The inventory now presents the distinct component-license conditions in one table and records the current Anthropic service-path uncertainty for Claude-attributed commit history. The future Apache-2.0 proposal remains limited to rights-cleared `mi50-arm` files. Linux-derived patches remain GPL-2.0-only, Armbian remains GPL-2.0, and ROCm retains its per-component NCSA/MIT/Comgr conditions. No root license or bulk SPDX declarations were added.

Documentation PR #17 head `c519de3cad8a6062fbfe8d164ccc7c90bd654aca` passed standard CI run [50040025020](https://github.com/HelaFaye/mi50-arm/actions/runs/50040025020): checks, ARM64 image-customizer execution, Linux 6.18 ARM64 AMDGPU TTM object compile, and ARM64 QEMU MI50-discovery-path tests.

The separate gfx906 compile run [50040025528](https://github.com/HelaFaye/mi50-arm/actions/runs/50040025528) passed x86_64 and AArch64 libdrm experiments plus gfx906 HSACO generation and the bitsandbytes HIP-backend compile. The self-hosted full ROCm/PyTorch/bitsandbytes MI50 job was skipped. These are hosted compile/fixture results, not physical MI50 runtime qualification.
