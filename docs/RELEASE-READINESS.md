# Image release readiness and maturity

This policy applies to every pre-release image produced by this repository,
including the MI50 Resolute Orange Pi 5 Plus image. It separates build-time
evidence from physical-hardware evidence. A successful compile is not a boot
test, and a boot test is not an accelerator validation.

## Release channels

Every image that is built successfully and passes the required image-integrity
audit is eligible for a pre-release. Pre-releases advance through three
evidence-based maturity tiers:

| Tier | Score | Minimum evidence | What the label means |
| --- | ---: | --- | --- |
| **Alpha** | 70/100 | All included source-built components compile (40 points) and the complete image-integrity gate passes (30 points) | The image is assembled, its included components compiled, and its on-disk structure and contents passed the defined audit. Physical boot and hardware operation may still be untested. |
| **Beta** | 85/100 | Alpha plus 3/3 successful Orange Pi 5 Plus cold boots (15 points) | The exact image has repeatedly booted on the target board and completed basic OS/first-boot checks. MI50 PCIe/driver/KFD and HIP workload validation may still be pending. |
| **Release candidate (RC)** | 100/100 | Beta plus all MI50 PCIe/driver/KFD checks (7 points) and the HIP workload gate (8 points) | The exact image has passed the defined board, accelerator-enumeration, driver, compute, parity, and inference-soak checks. It is ready for final acceptance, not automatically declared a stable release. |

The score is deliberately gate-based, not a subjective quality estimate.
Each gate is all-or-nothing; a partially completed gate earns zero points.
The score is the sum of weights for gates whose required evidence is present
and passes. Higher tiers require every gate from the preceding tier. A failed
higher-tier test does not erase a valid lower-tier result, but it must remain
visible in the manifest and release notes.

## Scoring gates

### 1. Included source-built components — 40 points

Award all 40 points only when every source-built component included in that
image has passed its build and target-architecture checks.

For the current core-only Resolute image, that means:

- **ARM64 ROCm/HIP core prefix:** the pinned cross-build completes; required
  target executables (hipcc, rocminfo, clang, and clang++) exist, are
  executable where required, and are identified as AArch64 ELF.
- **MI50 AMDGPU kernel module:** the kernel patch applies to the selected
  kernel source, the patched amdgpu_ttm.o compiles for the target kernel,
  Armbian completes the kernel build, and the finished image contains
  amdgpu.ko.

The image builder records the source revisions and the compile evidence.
Compile success does not establish that the binaries execute on the board or
that the driver works with a physical MI50.

Only components actually included in the image count. The current Resolute
core image does **not** include PyTorch, rocBLAS, hipBLAS, or bitsandbytes.
Their separate repository compile jobs do not count as included image
components and must not be advertised as installed in this image.

### 2. Image integrity — 30 points

Award all 30 points only when the image build completes and every required
read-only audit passes:

- the image is freshly generated for the run and has the expected Orange Pi
  5 Plus / Resolute identity;
- the partition table is GPT and the root partition is ext4;
- the packaged ROCm executables are AArch64 ELF;
- the packaged ROCm ELF dependency closure resolves inside the actual target
  root filesystem;
- all packaged ROCm symlinks resolve within /opt/rocm;
- the required MI50 environment, udev rules, systemd units, helper programs,
  and AMDGPU kernel module are present;
- the compressed image passes zstd -t;
- the raw image, compressed image, and split release stream have matching
  SHA-256 checksums, including a verified split/reassembly digest.

A failed or skipped required audit means no image pre-release is published.
A source build that compiles but cannot be assembled or audited is not an
alpha image.

### 3. Orange Pi 5 Plus boot — 15 points

Award all 15 points only after **3 of 3 successful cold boots** of the exact
image SHA-256 on an Orange Pi 5 Plus.

For each run, record:

- image SHA-256, board identity, boot medium, and test date;
- that power was fully removed before the boot (not merely a warm reboot);
- successful boot to the installed OS and completion of first-boot setup;
- kernel and distribution identity (uname -a and /etc/os-release);
- working local console and basic network connectivity;
- relevant boot log and kernel journal, with unresolved critical boot errors
  called out.

All three runs must pass. Repeating a boot on a different image build does
not accumulate toward this gate.

### 4. MI50 PCIe, driver, and KFD — 7 points

Award all 7 points only after **5 of 5 successful board cold-start checks**
with the MI50 connected through the intended PCIe/OCuLink arrangement.

Every run must show:

- the MI50 enumerates with the expected PCI vendor/device identity;
- the PCIe link is trained and the required BAR resources are assigned;
- amdgpu binds and completes its initialization without ring/IB test errors;
- KFD exposes /dev/kfd and the device is reported as gfx906 by rocminfo;
- kernel logs contain no unresolved PCIe, SMMU, coherency, or GPU reset
  errors that invalidate the run.

Save lspci -nnvv, dmesg, scripts/check-mi50.sh, and rocminfo output for
each run. This is a hardware gate: cross-compilation of the driver or presence
of amdgpu.ko in the image earns none of these points.

### 5. MI50 HIP workload — 8 points

Award all 8 points only when the exact image/build has:

- **10/10 successful** executions of tests/hip-smoke.hip compiled for gfx906;
- a complete scripts/gpu-parity.sh run against the HIP backend with all
  required operations passing against the CPU reference;
- at least **30 minutes** of continuous llama.cpp HIP inference using a
  recorded model, quantization, context, command line, and environment;
- no GPU reset, ring/IB failure, corrupted output, NaN/Inf result, or host
  instability during that soak.

Record throughput and relevant logs, but performance alone does not replace
correctness. A test skipped because no GPU is attached is not_tested, not
passed.

## Evidence and promotion rules

1. **Evidence is bound to the exact artifact.** Every boot or hardware report
   must include the exact raw image SHA-256 (and preferably the compressed-image
   SHA-256), source commit, Armbian commit, kernel version, board and MI50
   identity, test date, commands, results, and log references.
2. **No evidence carries across a rebuilt image.** Any change to the image,
   kernel, firmware, ROCm prefix, configuration, or source inputs creates a
   new artifact identity. Hardware gates return to not_tested until that
   new image is tested.
3. **Promotion preserves the artifact.** Promote the same image bytes by
   publishing a new tier release that references the same image SHA-256 and
   adds the newly collected evidence. Do not rebuild during promotion; a
   rebuild starts a new alpha qualification.
4. **Never infer a pass.** A missing log, skipped job, unavailable runner,
   compile-only result for a hardware test, or unverified report is
   not_tested. A test that ran and failed is failed. Neither state earns
   points.
5. **Make limitations explicit.** Release title, download notes, manifest, and
   release page must show the maturity tier and numeric score. The manifest
   must list each gate as passed, failed, or not_tested, plus the evidence
   reference or reason it is unavailable.
6. **RC is not a stable release.** RC means the defined qualification gates
   passed. Final stable publication remains a separate project acceptance
   decision and should preserve the RC evidence and image hash.

## Current Resolute image policy

The first downloadable build produced by MI50 Resolute image rebuild is
expected to be an **alpha pre-release (70/100)** once the two compile gates
and the complete image-integrity gate pass. Board boot, MI50 PCIe/driver/KFD,
and HIP workload gates are initially not_tested. They do not block alpha,
but they do block beta and release-candidate promotion.

The current build workflow cannot claim any maturity tier until an actual
image has been built, audited, checksummed, and published. Workflow YAML
validation, source tests, and component CI jobs alone are not an image
artifact.

## Independent platform package release readiness

The image maturity score above applies only to bootable images. A package does
not inherit an image's alpha/beta/RC status, and a passing image-integrity
audit does not prove that each package can be upgraded, removed or recovered
safely. A package may be released independently only after its own evidence
gates pass.

Package release gates are:

1. **Provenance and binary audit:** exact source/framework refs, configuration
   and patch hashes, current-run package freshness, verified source/cache
   provenance, package control metadata, ARM64 architecture, dependency
   closure, payload checks and SHA-256.
2. **Repository integrity:** signed `Release`/`InRelease` metadata,
   package-index hashes, a separately provisioned keyring and successful
   `apt-secure` verification. Never use `trusted=yes` or disable signature
   checks.
3. **Installation and upgrade:** clean ARM64 install, dependency resolution,
   upgrade from the prior package set, remove/reinstall and documented
   recovery on every advertised Debian/Ubuntu suite.
4. **Licensing and notices:** exact source/package license texts, firmware
   redistribution review and artifact-bound SBOM/notice records.
5. **Hardware evidence:** tracked per package family. Kernel, firmware,
   AMDGPU/KFD and ROCm hardware claims require relevant physical Orange Pi
   5 Plus/MI50 tests. User-space diagnostic packages do not acquire GPU
   qualification merely by being installed in a tested image.
6. **Promotion:** stable promotion copies the exact tested binary package
   files from testing; it does not rebuild them. Package SHA-256 values must
   remain identical across promotion.

Package alpha requires gates 1–4 and a successful clean installation. Package
beta additionally requires upgrade/removal/recovery tests across its full
advertised matrix. Hardware-qualified status requires the relevant physical
tests for that package family. Stable release requires explicit project
acceptance, a supported update path and no unresolved release-blocking
security, licensing or ownership issue.

The first-party signed MI50 APT archive is the planned primary route for both
Debian- and Ubuntu-based Armbian. A Launchpad PPA is optional and limited to
proper Debian source packages built for validated Ubuntu series and
architectures; it is not a destination for existing Armbian binary packages.
The repository-specific architecture, Armbian `custom_apt_repo` hook timing,
package ownership and remaining decisions are documented in
[MI50-PACKAGE-RELEASE-PLAN.md](MI50-PACKAGE-RELEASE-PLAN.md).

## QEMU and protocol-validation scope

The hosted ARM64 QEMU job exercises MI50 discovery fixtures against synthetic
PCI/sysfs/firmware trees, the power-cap helper against a disposable synthetic
sysfs tree, the AArch64 KFD GET_VERSION ioctl request layout, and the Resolute
image customizer plus installed systemd, udev, login-environment and first-boot
GPU-group paths. The KFD ABI test deliberately submits the request to
`/dev/null` and expects `ENOTTY`; it checks the ARM64 ioctl encoding and
expected non-KFD error boundary only. QEMU user-mode does not emulate the
RK3588 PCIe root complex, an MI50, /dev/kfd, AMDGPU scheduling, DMA coherency,
GPU BAR allocation, HIP dispatch, or GPU execution. These CI results do not
earn hardware-readiness points.

## Licensing and third-party notice gate — 2026-12-17

The proposed Apache-2.0 scope is limited to verified project-authored tooling, diagnostics, tests and documentation. Linux/Armbian-derived patches remain GPL-2.0-only/GPL-2.0 as applicable; ROCm component patches retain the exact component license files at the selected source pins; bitsandbytes remains MIT. See [`../CREDITS.md`](../CREDITS.md) and [`../THIRD_PARTY_INVENTORY.md`](../THIRD_PARTY_INVENTORY.md).

Do not publish an image until the exact image source closure, installed ROCm prefix license files, package notices, firmware terms and artifact-derived SBOM are retained in the release report. The local builder's notice collector binds the SBOM to the raw image SHA-256, verifies all pinned ROCm source checkout commits, retains the actual installed and source license/copyright texts, and records firmware hashes. License expressions remain `NOASSERTION` unless they can be substantiated. The kernel patch placeholder author metadata must be resolved before upstream submission. This inventory is not a legal opinion or proof of clearance.


## 2026-12-19 — exact published-image RK3588 QEMU result

The exact published Resolute prerelease image was integrity-verified and tested
in [MI50 run #50515105548](https://github.com/HelaFaye/mi50-arm/actions/runs/50515105548).
The release is
`mi50-resolute-alpha-448b0c8347d6-local-20261218T043538Z-936813`,
source commit `448b0c8347d6185b788f4e785c699dff71d9b566`, and raw image
SHA-256 `a5e82f47ff7698b56a2b32eac1474fa9e72e06c1aadbd4563214acd4a420f610`.
The job verified the release asset digests, reconstructed the raw image, and
confirmed that the pristine image remained unchanged after the test.

The on-disk RK3588 boot chain reached ROM/TPL/SPL, TF-A/BL31, U-Boot proper,
and `/boot/boot.scr`. U-Boot's EFI-manager probe for `mmc 1` failed, but
U-Boot then found the ext4 boot script and loaded the kernel, initramfs, and
device tree from the disk. The serial log reached `Starting kernel`, after
which no Linux login marker appeared before the 1,500-second timeout.

This is a **failed diagnostic emulation run**, not a cold boot of physical
hardware. It does not establish whether the remaining hang is caused by the
kernel, firmware handoff, or a limitation/bug in the experimental RK3588
QEMU model. Do not describe this as an MMC image-read failure or a successful
Linux boot. The image has not earned the 15-point Orange Pi boot gate: that
gate requires 3/3 physical cold boots of the exact image SHA-256. MI50 PCIe,
KFD, and HIP physical gates remain untested.


## 2026-12-19 — repeat exact-image QEMU result

The repeat on the same published image was run in
[MI50 workflow #50520542936](https://github.com/HelaFaye/mi50-arm/actions/runs/50520542936)
against integration candidate `cbfff728b40cc3c90d4ec88dba6ee363cd76865e`.
It independently rebuilt the experimental RK3588 QEMU emulator and
re-verified the exact raw image digest
`a5e82f47ff7698b56a2b32eac1474fa9e72e06c1aadbd4563214acd4a420f610`.
The serial sequence again reached ROM/TPL/SPL, TF-A/BL31, U-Boot, loaded
`/boot/boot.scr`, the kernel, initramfs and DTB, and printed
`Starting kernel`. It then produced no Linux login marker before the
1,500-second timeout.

This repeat confirms the previous emulator observation; it is not a new
successful boot. It also does not establish a physical-board failure. The
published image remains outside the physical 3/3 cold-boot gate, and the
Linux/emulator firmware handoff is unresolved.


## 2026-12-21 — current synchronized PR #23 candidate

The release-readiness candidate is `integration/all-open-prs-20261219@4f5fdf89ffc3a26a78b0dd2fbba57714d1ae79de`. It includes current MI50 `main` at `c3a8d3bb6f95feec85cb4f10cab3ee57c56a7cd1` as its second merge parent and compares 106 commits ahead / zero behind. This is a candidate-branch synchronization, not a release or production-main update.

Exact-head standard CI [#50766024983](https://github.com/HelaFaye/mi50-arm/actions/runs/50766024983), gfx906 compile [#50766024998](https://github.com/HelaFaye/mi50-arm/actions/runs/50766024998), and published-image RK3588 QEMU [#50766024989](https://github.com/HelaFaye/mi50-arm/actions/runs/50766024989) were all in progress when this section was recorded. Do not infer a pass from queued or running jobs.

The last completed exact-image run [#50524359016](https://github.com/HelaFaye/mi50-arm/actions/runs/50524359016) reached `Starting kernel` but timed out without a Linux userspace marker. It does not meet the physical cold-boot gate and does not establish a physical-board failure. The boot-handoff diagnosis is still open. MI50 device, PCIe/BAR, KFD, HIP and hardware inference qualification remain untested.

Keep the published Resolute image as alpha / hardware untested. ROCm 6.3.3 remains the production baseline; TheRock remains an isolated experiment. Preserve raw image hashes, manifests, SBOM and notice artifacts for any new release candidate.


## 2026-12-22 — RK3588 QEMU image-boot hang: root cause and test-only emulator fix

**Root cause, observed in emulation.** The published image (raw SHA-256 `a5e82f47ff7698b56a2b32eac1474fa9e72e06c1aadbd4563214acd4a420f610`) was booted locally with the same pinned emulator (`fd08bc046c7ec1871d2928fef91aa062cef8f326`), with `snapshot=on` so the image was not written. U-Boot autoboot was interrupted and the image's own kernel, initramfs and DTB were booted with a verbose serial console. The image's `armbianEnv.txt` sets `verbosity=1`, `earlycon` off and a splash, so the CI serial log shows nothing between `Starting kernel` and `login:` even on a healthy boot.

- **Without the new patch,** Linux 6.18.68 logged `npu failed to add subdomain nputop: -22`, and the `rockchip-pm-domain` probe failed as a whole. The root SD controller then reported `fe2c0000.mmc: deferred probe pending: … power-controller not ready`. Its DTB node uses `power-domains = <… 0x28>` (RK3588_PD_SDMMC). The initramfs printed `Gave up waiting for root file system device` and `ALERT! UUID=13ba8ed7-… does not exist`, then dropped to a shell. That is the silent CI timeout.
- **Cause:** the pinned PMU stub reports each power domain's repair status (`0x8290`) from that domain's own power bit only. Linux powers off the regulator-backed npu and vcodec domains at probe, then reads their sub-domains as still on, and genpd rejects an on child under an off parent.
- **With the patch,** the same image mounted `mmcblk1p1` at about 44 s guest time and printed `orangepi5-plus login:` at about 333 s with the verbose console. It went on to reach `multi-user.target` and `graphical.target`.

**Change.** `scripts/ci/test-mi50-resolute-rk3588-qemu.sh` now also patches `src/rk3588-stubs.c`: a powered-off npu reports nputop/npu1/npu2 off, and a powered-off vcodec reports venc0/venc1/rkvdec0/rkvdec1 off. This is a **test-only emulator modelling assumption, not measured RK3588 silicon behaviour.** The combined emulator patch (UART9 plus PMU parent gating) is saved as `rk3588-ci-emulator.patch`, with its SHA-256 in `emulator-pins.txt`. The later `tee` previously overwrote that file and dropped the patch hash; it now writes the commits and the hash together. The same modelling change was applied to Carbide's RK3588 direct-kernel smoke.

**Not established:** this is emulation only. It does not satisfy the 3/3 physical cold-boot gate, and it does not test MI50 PCIe/BAR, KFD, HIP or real PMU power sequencing. The image stays alpha / hardware untested. Exact-head published-image run [#50947372640](https://github.com/HelaFaye/mi50-arm/actions/runs/50947372640) at `acb0287048c933d695861bcbbf7b2af42882cb24` passed. It re-verified raw SHA-256 `a5e82f47…`, applied emulator patch SHA-256 `9df0775b21ec11aba99c14a62a1e041d009f516510f7818fbf119dd15e38fc44`, reached `Starting kernel` at 8 s and the serial `login:` marker at 287 s (`VERDICT: OK to 'login'`). This is the first emulated published-image boot to reach Linux userspace; it is still emulation, not the physical cold-boot gate. The previous head `f31c6fe` failed only in the harness lint, whose exact embedded-Python-block count was raised from 3 to 4 in `acb0287`.
