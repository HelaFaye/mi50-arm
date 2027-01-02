## 2027-01-02 — retained headless image-stage checkpoint

The source commit
[`0415ca3cdfd63010fecad2fcafe731f4e47630e2`](https://github.com/HelaFaye/mi50-arm/commit/0415ca3cdfd63010fecad2fcafe731f4e47630e2)
passed exact-commit standard CI
[53281987893](https://github.com/HelaFaye/mi50-arm/actions/runs/53281987893):
all four required jobs passed. The local retained run
`local-20270102T082627Z-1162386` now has passing kernel, RK3588 boot-chain,
and firmware attestations; firmware re-audit passed 26/26 checks. The retained
CI evidence JSON has SHA-256
`ce12e2aa35dc80cd4b50468a8794c0ea594f0b0fd74b6b43206f454190a38a64`.

The pinned Armbian build log reached
`TARGET-REACHED: Done building image [orangepi5-plus]` and copied a new raw
Resolute image candidate to `output/images`. The outer image-stage runner did
not complete its final audit/compression/manifest steps. The candidate is
therefore pending verification, not a passed image artifact.

Recovery inspection found no active Armbian build process or Docker
containers. The Armbian worktree still has the two expected temporary
compatibility-patch modifications, both of which pass exact reverse checks;
its `.tmp` workspace remains mounted on `/dev/loop0` through the retained
24 GiB scratch file. Do not start another build or remove that file until the
workspace is unmounted and the reversible patches are restored. The Dec 27
image set was preserved in the run's
`pre-image-output-archive-0415ca3cdfd6` directory and its six-file checksum
verification passed.

The current image wrapper also has an unassigned `KERNEL_LOG_TEXT` reference
under `set -u`; the current invocation must set it to the retained kernel
stage log until the code path is corrected. Physical Orange Pi/MI50 validation
remains untested. See the recovery checkpoint and exact paths in
[`docs/MI50-IMAGE-CI.md`](docs/MI50-IMAGE-CI.md).
## 2027-01-02 — package release architecture and CI review

Reviewed the exact branch head
`fix/rk3588-mi50-firstboot-diagnostics@7c9e4a0908d3cf7201da0267e20f9c3dbfba725a`.
Standard CI run
[53270098986](https://github.com/HelaFaye/mi50-arm/actions/runs/53270098986)
completed successfully: the static/checks job, ARM64 QEMU discovery/KFD job,
ARM64 AMDGPU TTM compile job and native ARM64 Resolute customizer job all
passed. Optional gfx906 workflow
[53270098943](https://github.com/HelaFaye/mi50-arm/actions/runs/53270098943)
passed the HSACO/bitsandbytes compile and both x86_64/aarch64 libdrm experiment
jobs; the self-hosted MI50 job was skipped. These results validate source and
compile contracts, not a fresh local package build, image build or physical GPU
operation.

Reviewed the exact pinned Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a` and confirmed its
`custom_apt_repo` extension hook in
`lib/functions/rootfs/distro-specific.sh`. The hook exposes
`CUSTOM_REPO_WHEN` for `rootfs`, `image-early` and `image-late`. Its
contract warns against adding repositories containing Armbian-produced
packages during `rootfs` and recommends avoiding possibly conflicting
sources during `image-early`; `image-late` follows the package installation
phase. The current MI50 extension does not yet implement this hook.

Added the canonical package release plan at
`docs/MI50-PACKAGE-RELEASE-PLAN.md` and linked it from the README, image build
guide, release-readiness policy and AGENTS guidance. The plan establishes a
first-party signed APT archive as the primary channel for Debian- and
Ubuntu-based Armbian, with an optional Launchpad PPA only for properly
source-packaged Ubuntu builds. It keeps image-time installation on the exact
audited local Armbian package artifacts and schedules APT source/keyring
injection for `image-late` only.

This is a documentation and architecture milestone, not a deployed package
repository. No public archive URL, storage host, signing key/fingerprint,
package manifest generator, publisher, PPA or `custom_apt_repo` integration
has been provisioned. The package inventory and kernel/firmware package-name
collision policy remain to be established from a successful fresh Armbian
build.

The previous local run
`local-20270102T080202Z-1108630-1-354fe8c2ad1503100a3946e37d13add7ed65f5e0`
still has passing kernel and boot-chain attestations but a failed firmware
audit: cache/source provenance was not established. The firmware cache-bypass
and freshness correction is present at the current branch head and has passed
standard CI; a new exact-head local firmware build/audit is still required.
Do not publish or reuse the failed firmware package.

Next: verify the documentation commit's exact-head CI, then create a new
source-bound local headless run and obtain a passing firmware attestation.
Inventory the actual packages from that run before choosing final package
names, dependencies and archive contents. Preserve all previous run
directories, caches, logs, packages and attestations.

---

## 2027-01-02 — headless firmware artifact-cache correction

The local run
`local-20270102T080202Z-1108630-1-354fe8c2ad1503100a3946e37d13add7ed65f5e0`
passed and attested the kernel and RK3588 boot-chain stages. Firmware-full
returned successfully from Armbian but the audit failed 9 of 30 checks. The
report identified eight failed remote-OCI provenance subchecks plus the
resulting audit exception. The package metadata contained only the
version-derived hash `1-SA0fd4-SM6569-Bfc71-R448a`; there was no OCI manifest,
pull, source checkout, archive or Linux firmware install evidence. Therefore
neither the verified-remote-cache nor local-source-build provenance path was
established. The package timestamp postdated the stage marker, but freshness
alone does not establish source provenance.

The exact pinned Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a` defines `full_firmware` as a normal
cached artifact. `lib/functions/artifacts/artifacts-obtain.sh` skips both
local/revisioned and remote caches only when `ARTIFACT_IGNORE_CACHE=yes`. Its
`artifact_full_firmware_build_from_sources()` then calls
`compile_firmware`; `lib/functions/compilation/packages/firmware-deb.sh`
fetches the pinned Armbian firmware object database with `do_checkout=no`,
fetches the pinned Linux firmware tree, runs `make DESTDIR=... FIRMWAREDIR=/lib/firmware install`,
and archives the exact Armbian firmware commit into the package.

The correction adds `ARTIFACT_IGNORE_CACHE=yes` to the firmware-full command,
requires the full-firmware .deb to postdate this stage's
`build-start.marker`, and adds a stage-specific contract test. The auditor
continues to require exact local source evidence or complete immutable OCI
cache provenance; it does not treat a re-versioned local package as an OCI
cache hit. Existing sources, Git objects, package caches, the previous firmware
package, and all failed-run evidence remain preserved.

The next local execution must use a new source-bound run after exact-head CI
passes. The previous kernel and bootchain attestations are valid for their
recorded source SHA and runner identity only; do not relabel or transplant them
into a different source revision.

---

## 2027-01-02 — headless boot-chain artifact-cache correction

The local diagnostic run
`local-20270102T073508Z-1069456-1-feb028145fe290830077528da067de9733557f4d`
passed the kernel stage and entered boot-chain packaging. The U-Boot package
contained both `idbloader.img` and `u-boot.itb`, but the boot-chain audit failed
before its rkbin/DDR/BL31 checks: the retained command log recorded the exact
pinned `BOOTSOURCEDIR` but did not contain a `Compiling u-boot` line. The audit
therefore correctly refused to bind a source checkout to a compile operation.

The cause is the boot-chain invocation omitting
`ARTIFACT_IGNORE_CACHE=yes`. The exact pinned Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a`, in
`lib/functions/artifacts/artifacts-obtain.sh`, checks that flag before looking
in local/revisioned and remote artifact caches. The kernel stage already sets
the flag; the U-Boot stage did not, allowing Armbian to reuse/re-version a
cached package without entering `compile_uboot()`.

The correction adds the cache-bypass flag to the U-Boot command and requires
the selected U-Boot .deb to be newer than the boot-chain stage's
`build-start.marker`. Existing source/object caches and the failed run's
outputs/logs remain preserved. The source-selection audit remains strict:
`BOOTSOURCEDIR` must match the actual compile path, and the selected worktree
must resolve to the exact pinned Radxa U-Boot commit. No new local build should
start until the correction passes exact-head standard CI.

At the pre-fix source head `feb028145fe290830077528da067de9733557f4d`,
standard CI run [53265480757](https://github.com/HelaFaye/mi50-arm/actions/runs/53265480757)
passed all four required jobs and gfx906 audit run
[53265480724](https://github.com/HelaFaye/mi50-arm/actions/runs/53265480724)
passed; those results do not validate the correction commit.

---

## 2027-01-01 — physical bring-up evidence review and shared builder reuse

### Hardware report provenance and findings

The EndeavourOS host copied both directories from the MicroSD root filesystem
in read-only mode (ext4,ro,noload) into ~/mi50-bringup-evidence/. The archive
was 267 KiB and contained 20261230T134907Z-1097 and
20261230T151148Z-6284. The latest symlink resolved to the latter. These are
two collector snapshots of the **same Linux boot**, not two independent
hardware boots: both identify the same 13:46:51 boot record and image/kernel
identity.

Recorded image provenance: mi50-arm
b0fb9fc2bd79fcb9e25fb07f72df2d6df59a3be7, Armbian framework
3342199060c4d79079e2bca39b31ef089697429a, and Linux/Rockchip kernel
6.18.70-current-rockchip64 (source abbreviated faea3d7). The old collector
emitted 16-vbios.json and 17-opencl.txt; it predates the diagnostic branch's
16-pci-vbios.json and 18-bar5-probe.json. This is an image-provenance mismatch,
not a collector failure.

Confirmed from the raw journal and PCI report:

- The MI50 endpoint enumerates as 1002:66a1; link training is present
  (GPU-side link reports Gen4 x16, RK3588 uplink Gen3 x4).
- BAR0 requests 16 GiB and BAR2 requests 2 MiB; both allocation attempts
  report no space against the root bridge's described 1 GiB prefetchable
  aperture. BAR5, 512 KiB, is assigned. This establishes a resource-allocation
  failure, not that 1 GiB is the silicon's absolute limit.
- AMDGPU binds, maps BAR5 at 0xf0200000, reports MCBP enabled, then loops on
  trn=2 ACK should not assert! wait again !. The later journal has 10,190
  occurrences. No [drm] Initialized amdgpu marker or KFD gfx906 topology
  registration is present.
- The old report's VBIOS EIO came from a helper that toggled the PCI ROM
  sysfs enable attribute and read the ROM; the exact failing operation is
  unknown. The new collector uses the driver's cached debugfs VBIOS blob
  read-only and does not enable PCI ROM or write PCI configuration.
- The AER HeaderLog was recorded as
  40000001 00000001 f0203978 00000000. It is a clue to correlate, not proof
  by itself that a BAR5 read failed.
- rocminfo is absent by design in this headless image, which records
  rocm_payload_included=false; that absence is not a ROCm runtime failure.

### Shared build-host assessment

The removable ext4 builder volume is mounted at
/run/media/hela/19c7eeb5-52f1-4c37-8483-e37745655fc7; at inspection it had
97 GiB available. Existing mi50-builder/ArmbianOPi5P occupied 45 GiB,
including a 25 GiB Armbian cache and 7.6 GiB output in the checkout keyed by
the older platform SHA. Prior kernel/bootchain/firmware attestations belong to
cc82aff216c9cce86785b89d571647857ef26104, not the new diagnostic source;
they are historical evidence and are not reusable stage attestations for
this diagnostic run.

The developer mi50-arm checkout is intentionally left untouched at dirty/
divergent branch feat/cross-rocblas-hipblas; the mi50-arm-bringup detached
checkout at b0fb9fc2 contains the uploaded evidence as untracked user data.
The local scripts at those two revisions do not include the diagnostic
branch's headless runner. The build runner fetches an exact detached source
snapshot and will not switch either checkout.

Docker currently selects /run/containerd/containerd.sock; both /var/lib/docker
and /var/lib/containerd are on the encrypted system filesystem (54 GiB
available at inspection). The external containerd-root is not yet active or
verified. Do not set MI50_CONTAINERD_ROOT to it until the docker-armbian
profile is activated and the live containerd process is confirmed to use that
root.

### CI and next steps

At diagnostic branch head 4e9856c898ac4cf7de7923197347b9c219053ee8:
standard CI run [53247770923](https://github.com/HelaFaye/mi50-arm/actions/runs/53247770923)
passed all four required jobs (checks, ARM64 QEMU discovery/KFD,
AMDGPU TTM/virt/device object compile, and Resolute customizer). gfx906
compile run [53247771020](https://github.com/HelaFaye/mi50-arm/actions/runs/53247771020)
also passed; it is not the headless image's CI prerequisite.

The headless runner is being extended with an explicit, validated Armbian
cache-reuse mode: a caller-supplied existing build checkout must match the
pinned framework commit, exact Armbian origin, clean tracked state, and
populated cache. The reuse threshold is 80 GiB; fresh checkouts retain
120 GiB. Component and image stage checks remain in place, and old outputs
and attestations do not satisfy the diagnostic patch audit. The containerd
storage helper now requires an exact match with the live dockerd-selected
daemon root before accepting an external path.

No new Armbian build or physical boot has been started. Next: run the read-only
preflight with the verified existing Armbian checkout selected; activate and
verify external containerd before supplying its path; inspect and preserve
existing stage runs; then start the kernel stage. On the next hardware boot,
paste summary.txt, results.json, 16-pci-vbios.json, 18-bar5-probe.json, and
selected SR-IOV/MCBP lines from 06-dmesg.txt / 07-kernel-journal.txt.
Uploads are not a prerequisite for this handoff.

# Testing

This records what has been tested, how, and what still needs the real
hardware (Orange Pi 5 Plus plus an MI50). The audit ran on 2026-11-03/04 in a
4-core x86_64 Ubuntu 24.04 container with no GPU, plus Ubuntu 24.04 and
Debian trixie **arm64** chroots under qemu-user.

## Results

| Area | What was done | Result |
| --- | --- | --- |
| Shell scripts | `shellcheck` on every script, the tests and the Armbian extension | clean |
| `tune-rk3588-pcie.sh` | `tests/test-tune-rk3588-pcie.sh`: fake RK3588 CPU-capacity and IRQ fixtures verify highest-capacity online CPU selection, amdgpu-only IRQ targeting, KSM dry-run output, no mutation in dry-run mode, and refusal to apply against a fixture root | passed in exact-head standard CI [50004869999](https://github.com/HelaFaye/mi50-arm/actions/runs/50004869999); separate gfx906 compile workflow [50004870029](https://github.com/HelaFaye/mi50-arm/actions/runs/50004870029) remains in progress |
| `check-mi50.sh` | `tests/test-check-mi50.sh`: synthetic fixtures for endpoint-vs-upstream link state, PCI Command Mem/BusMaster bits, BAR0/2/5 resources, zero-flags BAR allocation failures, BAR5 assignment, AMDGPU init completion, KFD gfx906 topology, all-ones Vega20 VF-register reads, mailbox acknowledgement failures, VBIOS/ReBAR, VFIO, coherency, ring failures and no GPU | 23/23 on x86_64; the current exact-head standard CI run [52266960471](https://github.com/HelaFaye/mi50-arm/actions/runs/52266960471) passed the checks job and ARM64 QEMU discovery/service-path job. All hardware access is mocked; this is not a board/system-image boot |
| `mi50-set-power-cap` | `tests/test-mi50-power-cap.sh`: synthetic PCI sysfs and hwmon fixtures for matching MI50, unrelated GPUs, absent device, missing power-cap attribute, min/max rejection, disabled setting, and invalid configuration | 7/7 under ARM64 userspace via QEMU; file writes are confined to a temporary synthetic sysfs tree |
| `arm-cpu.sh` | `tests/test-arm-cpu.sh`: 9 cases on fake `/proc/cpuinfo` and capacity trees (RK3588, a mixed machine where only the fast cores have i8mm, a uniform Neoverse-V2 server, x86) and fake llama.cpp builds (portable, i8mm, ARMv8.6, native, missing) | 9/9 on x86 |
| `cpu-threads-bench.sh` | `tests/test-cpu-threads-bench.sh`: a stand-in `llama-bench` whose speed depends on threads, pinning and spin; fake RK3588 and uniform-core trees. Checks the setups, the masks, that the spin goes only to `+spin` runs (`GOMP_SPINCOUNT` for OpenMP builds, `--poll 100` otherwise), the reversed second round, the averages and the named winners, and the failure exits | 9/9 on x86 |
| `gpu-parity.sh` | `tests/test-gpu-parity.sh`: a stand-in `test-backend-ops` for a matching GPU, a mismatching one and a CPU-only build; plus a real `test-backend-ops` from llama.cpp b12242 on a CPU-only machine (exit 3, "no GPU backend") | 4/4; the real binary behaved as the stand-in |
| Test suite sensitivity | Mutation test: broke BAR detection on purpose | suite caught it (5/6) |
| Kernel patch | `patch --dry-run` against `amdgpu_ttm.c` from v6.12, v6.18, v7.3, master (7.4-rc1) | applies to all 4 |
| Kernel patch | Cross-compiled `amdgpu_ttm.o` for arm64 against v6.12 with `DRM_AMDGPU=m` and `HSA_AMD=y` | compiles |
| Armbian extension | Applied its options to Armbian's real `linux-rockchip64-current.config`, then ran `olddefconfig`; `tests/test-mi50-armbian-image.py` also asserts `HSA_AMD` and `DRM_AMDGPU` are enabled and `prepare-mi50-resolute-image.sh` activates `ENABLE_EXTENSIONS=mi50-amdgpu` | all options resolve (after adding the memory-hotplug dependencies the first run showed were missing); the new kernel/Resolute-profile wiring assertions pass in exact-head CI run [48908693663](https://github.com/HelaFaye/mi50-arm/actions/runs/48908693663) |
| Package names | Every apt package the scripts install, checked with `apt-cache policy` on arm64 | all exist on Ubuntu 24.04 and Debian trixie (the firmware package differs per distro, as documented) |
| Firmware | Downloaded Debian trixie's `firmware-amd-graphics` (arm64) | contains 14 `amdgpu/vega20_*` blobs |
| `build-llamacpp.sh vulkan` | Full build, then inference on Mesa's software Vulkan device (`GGML_VK_VISIBLE_DEVICES=0`, `-ngl 99`, stories15M Q4_0) | builds, and generates coherent text |
| `build-rocm-aarch64.sh` | **Full build of all 12 stages** (LLVM, device-libs, comgr, hipcc, ROCR, rocminfo, HIP, hipBLAS-common, rocBLAS with gfx906 Tensile kernels, hipBLAS), including resuming from a stage | builds after fixing 4 bugs (below); about 12 GB of disk, with LLVM taking about 1.5 h on 4 cores |
| hipcc | Compiled `tests/hip-smoke.hip` for gfx906 and unbundled the code object | contains `amdgcn-amd-amdhsa--gfx906` |
| rocBLAS | Inspected the installed Tensile library | 156 gfx906 kernel/library files |
| `build-llamacpp.sh hip` | Full build against the self-built ROCm | builds; `libggml-hip.so` carries 44 MB of gfx906 device code; runs and reports "no ROCm-capable device" without a GPU |
| Proxmox | Checked Proxmox's own sources: `pve-kernel` (arm64 is a supported arch; config = Ubuntu arm64 annotations + overrides that don't touch amdgpu; patches are applied with `patch --batch -p1`), `pve-container` (`devN` syntax, gid mapping, generated cgroup rules), Ubuntu's arm64 `7.0.0-42-generic` kernel config (`DRM_AMDGPU=m`, `HSA_AMD=y`, `HSA_AMD_SVM=y`, `PCIE_ROCKCHIP_DW_HOST=y`), edk2-rk3588's PCIe ACPI tables (`_CCA 0`, no `_DSM`, 768 MiB MEM64), and the patch applies to v7.0 | consistent with docs/PROXMOX.md; a Proxmox install on the board is **not** tested |
| Source claims | Checked against upstream source: VFIO's coherency requirement, the RK3588 DT PCIe windows and SMMU, edk2-rk3588 `_CCA`, KFD's PCIe-atomics rules, amdgpu BAR resizing, sysfs `resourceN_resize`, `drm_arch_can_wc_memory`, TTM page handling, libhsakmt userptr allocation, Armbian config/patch/extension mechanics, llama.cpp flags | see [docs/BLUEPRINT-REVIEW.md](docs/BLUEPRINT-REVIEW.md) and [docs/KERNEL.md](docs/KERNEL.md) |

The ROCm build ran natively on x86_64. LLVM's target list is `host;AMDGPU`, so
on the board the same script builds for AArch64. ROCR and CLR are **not**
portable as shipped (unguarded x86 intrinsics); `build-rocm-aarch64.sh` now
applies patches 0002, 0003 and 0007, which the December 2026 audit verified
apply idempotently to fresh `rocm-6.3.3` checkouts. An earlier version of this
file called the host-dependent code "ordinary portable C++"; that was wrong.
Building on real arm64 hardware is still worth doing once; see below.

## 2026-12-30 — engineering handoff: VBIOS EIO and incomplete MI50 bring-up

### Source state and validation

- Repository: HelaFaye/mi50-arm
- Working branch: fix/rk3588-mi50-firstboot-diagnostics
- Verified branch head: e7c4e3c8d31ee4a27ec252bd9a38a2aab3ca3c71
- The branch is separate from the older headless image work. Do not modify PR #31 or assume that this branch has been merged or that an image built from it has been booted.
- Root AGENTS.md was read. Continue this record and docs/HARDWARE-TESTS.md; do not create a parallel status tracker.
- Exact-head standard CI run [52266960471](https://github.com/HelaFaye/mi50-arm/actions/runs/52266960471) completed successfully: checks, ARM64 QEMU discovery/KFD/service-path, native ARM64 Resolute customizer, and pinned Linux 6.18.70 ARM64 AMDGPU object compilation all passed.
- Exact-head supplemental workflow [52266960485](https://github.com/HelaFaye/mi50-arm/actions/runs/52266960485): gfx906 HSACO/bitsandbytes compile and libdrm x86-64 and ARM64 builds passed; the self-hosted physical-MI50 job was skipped.
- These are source, compile, fixture, customizer and emulation results. They do not prove a built image or physical MI50 initialization. The repository record still contains no image manifest proving that commit e7c4e3c was built and no hardware report proving that image was booted.

### New physical observation: dashboard photo

The uploaded photograph shows the MI50 at 0000:03:00.0, PCI ID 1002:66a1, on an Orange Pi 5 Plus running a kernel identified on screen as 6.18.70-current-rockchip64. The dashboard run identifier is:

    20261230T151148Z-6284

The visible summary reports 13 PASS, 2 WARN and 1 FAIL. Readable checks include:

- Board identity: Xunlong Orange Pi 5 Plus.
- PCI sysfs sees vendor 0x1002 and device 0x66a1; lspci identifies Vega 20 / Radeon Pro VII.
- Host PCIe link is Gen3 x4, matching the RK3588 uplink target.
- AMDGPU is bound; CONFIG_DRM_AMDGPU=m, CONFIG_HSA_AMD=y, CONFIG_DRM_AMDGPU_USERPTR=y and CONFIG_HSA_AMD_SVM=y.
- Vega20 firmware files are present; /dev/kfd exists; renderD128 exists.
- Warning: the PCIe host bridge is not DMA-coherent.
- Failure: “0000:03:00.0: VBIOS could not be read: [Errno 5] Input/output error”.
- Warning: OpenCL (Rusticl) lists no radeonsi device.
- The screen reports 30 Vega20 firmware files.

Interpretation limits:
- Enumeration, a bound driver, /dev/kfd and a render node are necessary lower-layer signs, not proof of completed AMDGPU initialization, a registered gfx906 KFD topology node, working BAR5 registers, working VRAM, or usable Vulkan/ROCm.
- The visible dashboard does not show BAR0/BAR2/BAR5 assignments, the resource0_resize mask, PCI_COMMAND, the raw Vega20 VF register, MCBP diagnostics, the AMDGPU initialization-complete marker, or the isolated BAR5 probe. Those are still unknown for this boot.
- “30 Vega20 firmware files” is a file-presence count for GPU microcode payloads. It is not a VBIOS identity, VBIOS integrity check, or proof that each firmware component loaded successfully.
- The non-coherent warning describes the RK3588 PCIe/DMA topology. It is expected on this host and does not by itself establish that patch 0001 is absent. The patch's write-combined GTT handling does not turn the PCIe link into a hardware-coherent link and does not make VFIO passthrough safe.
- The archived report later resolves the EIO source and image lineage. Its `results.json` records `source_manifest.mi50_arm_commit=b0fb9fc2bd79fcb9e25fb07f72df2d6df59a3be7`, not the current diagnostic branch. The corresponding `mi50-vbios-identify.py` implementation calls `read_rom()`, which writes `1` to the PCI `rom` sysfs attribute, reads the ROM, and writes `0` in a `finally` block. The caught `OSError` is then rendered as “VBIOS could not be read”. The failure is therefore in that PCI ROM sysfs enable/read/disable sequence; the report does not distinguish which of those individual operations returned EIO. It is not an error from `vbios_version` or the cached debugfs blob. The newer diagnostic branch deliberately does not enable or read PCI ROM sysfs.

### Suspected causes, ranked by current evidence

1. **PCI resource-window exhaustion, especially the VRAM BAR0 — high priority; already observed on the earlier 2026-12-28 boot.** That boot recorded a 16 GiB BAR0 and 2 MiB BAR2 failing allocation, while BAR5 was assigned at 0xf0200000 with a 512 KiB window. The pinned RK3588 DTS describes a 1 GiB 64-bit prefetchable outbound window. A fixed 16 GiB prefetchable BAR0 cannot fit that window. This is a confirmed allocation problem on the earlier boot, but the photo does not show whether the BAR layout changed on the 2026-12-30 boot. BAR2 is a separate 2 MiB doorbell resource; inspect its actual bridge/window allocation independently rather than assuming that shrinking BAR0 resolves it. The DTS window is a configured outbound range, not proof of the RK3588 silicon/ATU absolute limit. Do not enlarge it without TRM-backed analysis.

2. **BAR5 register MMIO not responding, potentially producing a false VF classification and forced MCBP — high impact; plausible but unproven.** The pinned Linux 6.18.70 path reads Vega20 mmRCC_IOV_FUNC_IDENTIFIER at dword index 0x0DE5 / BAR5 byte offset 0x3794. Bit 0 set marks a VF. If an inaccessible register read returns 0xffffffff, bit 0 is also set; amdgpu then classifies the physical card as a VF. amdgpu_device_set_mcbp() forces MCBP on for a detected VF, overriding amdgpu.mcbp=0. The previous boot's recurring xgpu_ai mailbox ACK messages are consistent with a bad VF/initialization path, but no all-ones register value has yet been observed. BAR5 being assigned/mapped is not proof that the device returns valid register data.

3. **A failing VBIOS read path — explicit on the photo, but the interface and cause are unknown.** PCI ROM sysfs, the AMDGPU vbios_version attribute, and the already-cached debugfs amdgpu_vbios blob are three distinct interfaces. An EIO from one does not prove that all three fail or that the board VBIOS is corrupt. The current diagnostic helper deliberately never writes 1 to the PCI rom attribute and never reads that attribute. It only stats it, reads vbios_version if available, and separately tries a bounded read of the cached AMDGPU debugfs blob. The report must identify which interface produced the photographed failure before selecting a remedy.

4. **VBIOS identity, integrity, or board/PCB mismatch — possible, not established.** The card has been described as Radeon-flashed, but the exact currently installed image/part number and its compatibility with this physical 32 GB board have not been recorded in the supplied evidence. Community comparisons list 113-D1631711-100 as a 32 GB MI50 BIOS without ReBAR and with a 16 GiB BAR0; 113-D1631700-111 as a 32 GB MI50 BIOS with ReBAR; and 113-D1640200-043 / 113-D163A1XT-045 as other ReBAR-capable 32 GB options. This comparison is not a board-specific compatibility approval. Confirm the original PCB, memory configuration, current image identifier and a read-only backup before even proposing a flash. No VBIOS write is authorized by this handoff.

5. **Non-coherent PCIe DMA / GTT behavior — real platform constraint, but not the leading explanation for a VBIOS ROM read EIO.** RK3588's PCIe path is non-coherent. Patch 0001 is intended to use write-combined GTT mappings for the non-coherent host. This can affect CPU/GPU memory visibility and later ring/IB/runtime correctness. It does not repair a missing BAR allocation, prove BAR5 MMIO access, change the device-tree dma-coherent property, or make VFIO passthrough viable. Verify the actual booted kernel contains the patch; the warning alone cannot establish that.

6. **Mesa Rusticl/radeonsi userspace discovery — likely downstream until kernel bring-up is proven.** The OpenCL warning may be caused by incomplete AMDGPU probe/initialization, absent or mismatched Mesa radeonsi components, Rusticl configuration, or ICD/loader packaging. It should not be treated as the primary hardware failure while the VBIOS/BAR/kernel state is unknown. Revisit only after the kernel initialization marker, KFD gfx906 node and a basic Vulkan device are established.

7. **Firmware load, power, cabling or link instability — lower priority on the visible evidence, still check logs.** A Gen3 x4 host link and successful enumeration make a total link/power failure less likely, but do not exclude AER errors, resets, marginal power sequencing, or a device firmware/PSP/SMU load error. A count of firmware files is not a load-success test. The MI50 requires active forced-air cooling and stable external PSU power; keep the GPU PSU on before powering the board.

### Required handoff sequence

1. **Preserve the 2026-12-30 report before another reboot.** Retrieve the complete directory corresponding to /var/log/mi50-bringup/20261230T151148Z-6284, not just the dashboard photograph. Prioritize summary.txt, results.json, 13-check-mi50.txt, 04-pci-inventory.txt, 05-pcie-tree.txt, 06-dmesg.txt, 07-kernel-journal.txt, 10-kernel-config.txt, 14-device-tree.txt, 15-firmware.txt, 16-pci-vbios.json and 18-bar5-probe.json. Include any 17-vbios-cache-*.rom only for controlled local examination; do not commit firmware/ROM bytes. Redact hostnames, serials and network identifiers before sharing. The user cannot type commands on the board; use the existing report/boot-media transfer path or the automated collector, not an interactive command request.

2. **Establish exact image lineage.** Identify the image manifest/source SHA, kernel package/build identity, booted kernel and versions/hashes of mi50-bringup-collect.py, mi50-bringup-pci.py and check-mi50.sh. The suffix 6.18.70-current-rockchip64 is not a source-commit fingerprint. Specifically establish whether the 2026-12-30 image contains branch head e7c4e3c. The current branch's diagnostic collector should produce PCI/BAR/ReBAR and cached-VBIOS metadata plus raw VF/MCBP lines; the screenshot alone does not demonstrate that this collector version ran.

3. **Resolve the exact VBIOS EIO source.** Search the saved results and raw check output for the literal error and its details. Determine whether the failing operation was PCI rom sysfs, vbios_version, debugfs amdgpu_vbios, or another helper. Compare the error with 16-pci-vbios.json: vbios_version value/error, PCI ROM metadata (read=false by policy), debugfs mount state, cached blob status, actual read byte count, SHA-256, PCIR header and board part-number strings. Inspect dmesg/journal for ATOM BIOS, PSP, VBIOS, firmware load, SMU and reset errors. Do not “fix” EIO by enabling PCI ROM sysfs during this diagnostic phase.

4. **Resolve BAR allocation and ReBAR from raw evidence.** Read the complete endpoint resource table, lspci -vvv endpoint and every bridge/root-port window, failed-assignment dmesg lines, resource0_resize and resource2_resize masks. The helper parses the Linux ReBAR capability mask as hexadecimal; bit 8 means 256 MiB support. The sysfs selector value 8 is a separate value used to select 256 MiB. Do not write the selector yet. Determine whether BAR0 can be legally resized before AMDGPU binds and separately why BAR2 was not assigned. Check upstream root-port Region allocations; do not mistake the switch-to-GPU Gen4 x16 downstream hop for the RK3588 Gen3 x4 uplink.

5. **Correlate the two reads of the Vega20 VF register.** Extract the kernel's SR-IOV diagnostic line and MCBP diagnostic line. Compare the kernel RREG32 result with 18-bar5-probe.json, which attempts only the single read-only dword at BAR5 offset 0x3794 in an isolated child. Interpret as follows:
   - 0xffffffff/all_ones: BAR5/device register access is not trustworthy; VF=1 may be a false positive. Stop and diagnose resource/bridge/MMIO readiness.
   - A live non-all-ones value with VF=0: the false-VF theory is not supported; continue with other kernel init/mailbox/firmware failures.
   - A live non-all-ones value with VF=1: investigate why the physical card is reporting VF state and inspect virtualization/VBIOS context.
   - Kernel and userspace values disagree: preserve both and investigate access timing, register path and device readiness; do not widen the MMIO probe.
   The collector syncs the baseline before this optional isolated read. Do not replace it with broad BAR dumps or repeated reads.

6. **Establish actual kernel/KFD completion before userspace tuning.** Require the [drm] Initialized amdgpu completion marker for 0000:03:00.0, a KFD topology node whose gfx_target_version is 90006, clean ring/IB tests, no continuing mailbox ACK loop, and a Vulkan device. /dev/kfd and renderD128 existence alone do not pass this gate. If firmware file loads fail, identify the exact missing/failed firmware component; do not infer success from the 30-file count. Only after kernel/KFD completion should Mesa Rusticl/radeonsi and ROCm discovery be investigated as separate userspace layers.

7. **Choose a reversible fix only after the evidence identifies the failed layer.** If 256 MiB ReBAR is genuinely advertised and the resource windows allow it, propose a pre-driver BAR0 resize as a separately authorized experiment, with a documented recovery path. If ReBAR is absent, identify the exact VBIOS and board compatibility before considering a compatible ReBAR-capable image; first preserve the original VBIOS and its hash on a safe host. If BAR0 is made small but BAR2 still cannot be allocated, resolve bridge/window accounting separately. If the VF register remains all ones, resolve BAR5/MMIO access before attempting ROCm, Rusticl or performance tuning.

### Explicit safety boundaries

Until the raw bundle is reviewed and the user explicitly approves a specific operation: do not enable/read PCI ROM sysfs; do not write PCI config; do not resize BAR0/BAR2; do not unbind/rebind AMDGPU; do not write BAR/MMIO registers; do not flash a VBIOS; do not change the device-tree windows speculatively. Preserve the original report and all failed evidence. Keep all ROM artifacts out of Git. Do not use amdgpu.mcbp=0 as a supposed VF workaround: the pinned driver forces MCBP on when it classifies the device as a VF.

### Current disposition

The dashboard and archived raw report establish PCIe enumeration, the Gen3 x4 RK3588 uplink, failed 16 GiB BAR0 and 2 MiB BAR2 allocation, a 512 KiB BAR5, no reported ReBAR capability, an EIO from the old PCI ROM sysfs access sequence, and a persistent AMDGPU mailbox acknowledgement loop. They do not establish a live BAR5 VF register value, the physical VBIOS part number, completed AMDGPU initialization, or a KFD gfx906 topology node. The exact diagnostic branch is CI-green and has not yet been built or physically booted. Keep the next action read-only: build the verified diagnostic image, then compare its kernel and isolated userspace BAR5 reads before proposing any hardware-changing experiment.

## 2027-01-01 — review of archived 2026-12-30 hardware reports

The user supplied the complete archive `mi50-bringup-evidence.tar.gz`, containing
both `20261230T134907Z-1097` and `20261230T151148Z-6284`. Both reports were
inspected directly, including their manifests, JSON, PCI inventory, dmesg,
kernel journal, checker output, Vulkan/OpenCL results and VBIOS JSON.

### Exact image provenance

Both `results.json` files carry the same source manifest:

- `mi50_arm_commit`: `b0fb9fc2bd79fcb9e25fb07f72df2d6df59a3be7`
- Linux kernel source: `faea3d7bf80f735e5d82e7aff9702cf9001fdb07`
- Kernel release: `6.18.70-current-rockchip64`
- Armbian framework: `3342199060c4d79079e2bca39b31ef089697429a`
- Board: Xunlong Orange Pi 5 Plus; image profile: headless Resolute
- `rocm_payload_included=false`

The image therefore predates the integrated first-boot diagnostic branch. Its
VBIOS helper is the older `mi50-vbios-identify.py`; it does not contain the
new `mi50-bringup-pci.py` snapshot, raw kernel VF/MCBP instrumentation, or
isolated BAR5 probe. `16-vbios.json` is the old schema, not
`16-pci-vbios.json`.

The old helper's `read_rom()` explicitly writes `1` to
`/sys/bus/pci/devices/0000:03:00.0/rom`, reads that file, and writes `0`
in `finally`. The captured `[Errno 5] Input/output error` is from this
PCI ROM sysfs sequence. The helper collapses all `OSError` exceptions into
the same JSON error, so the bundle cannot say whether enabling ROM decoding,
reading ROM bytes, or disabling ROM decoding failed. This was not a
`vbios_version` read or a cached debugfs read. The old helper's temporary
ROM-enable operation writes PCI configuration state; it is not a VBIOS flash,
but the new diagnostic path correctly avoids this operation entirely.

### These are two snapshots of one boot, not two separate boots

Both report journals obtained through `journalctl -k -b` begin with the same
kernel boot timestamp, 2026-12-30 13:46:51. The earlier collector ran at
13:49:07 and its dmesg snapshot reaches uptime 126.739 seconds. The later
collector ran at 15:11:48 and its dmesg snapshot reaches uptime 5103.011
seconds. The boot arguments and image manifest are identical. Treat these as
two observations of the same boot: an early snapshot and a later snapshot
after the AMDGPU mailbox loop continued for about 85 minutes.

The early dmesg contains 250 `trn=2 ACK should not assert! wait again !`
messages. The later dmesg ring-buffer snapshot contains 3,024; its persisted
kernel journal contains 10,190 occurrences, from the original 13:46:51 probe
through 15:11:46. These are counts from different log captures, not
independent boots or different kernel builds.

### PCI allocation and topology findings

The raw kernel journal records:

- BAR0: `0x400000000` bytes = 16 GiB, 64-bit prefetchable; allocation failed
  with `can't assign; no space`.
- BAR2: `0x00200000` bytes = 2 MiB, 64-bit prefetchable; allocation also
  failed with `can't assign; no space`.
- The aggregated bridge demand is `0x400200000` bytes (16 GiB + 2 MiB).
  The root bridge and both AMD switch bridges report that their corresponding
  prefetchable bridge window could not be assigned.
- BAR5 is assigned at `0xf0200000`, size 512 KiB, as 32-bit non-prefetchable
  memory. AMDGPU maps this as its register MMIO aperture.
- Endpoint PCI Command is `Mem+`, `BusMaster-`; memory decoding is enabled,
  bus mastering is not.
- The host/root uplink and switch upstream port are Gen3 x4 (8 GT/s x4);
  the switch downstream port and GPU endpoint are Gen4 x16 (16 GT/s x16).

The kernel log explicitly confirms that the root bus was given the
1 GiB prefetchable resource from the pinned DTS:
`[mem 0x900000000-0x93fffffff]`. It also reports the DesignWare iATU
as 8 outbound windows, 8 inbound windows, 64 KiB alignment and an 8 GiB
region-boundary limit. The `lspci` bridge view reports a 2 MiB 32-bit
non-prefetchable forwarding window at the RK3588 root bridge, 1 MiB at each
intervening switch bridge, and the prefetchable forwarding window as
`[disabled]`. These observations are consistent: Linux has the 1 GiB
prefetchable root-bus resource, but cannot program the bridge windows for the
requested aggregate prefetchable demand of 16 GiB + 2 MiB. The DesignWare
`limit 8G` log field is a region-boundary constraint, not evidence that the
available prefetchable aperture is 8 GiB; the root-bus resource actually
listed by this boot is 1 GiB. A BAR0 ReBAR size small enough to fit, plus BAR2,
could change the bridge-window assignment outcome, but this report says the
endpoint exposed no ReBAR capability. Do not infer that a 16 GiB BAR can be
mapped by enlarging the DTS range alone or adjust the DTS/iATU speculatively.

The old VBIOS JSON reports `resizable_bar_capability=false` and
`resource0_resize=null`. This is evidence that this endpoint/image did not
expose a usable ReBAR capability through the captured config-space walk; it
does not identify the VBIOS part number. The PCI ROM read failed, so the
physical VBIOS identity remains unknown. The BAR0/2 zero-resource state also
explains why the old checker printed `Done: 0 failure(s)`: that version
missed resources with zero flags and did not fall back to the kernel's
explicit BAR allocation-failure messages. The newer checker adds that
kernel-log fallback and synthetic regression coverage.

### Driver and userspace state

At the start of AMDGPU probe, the log records:

- AMDGPU enables the PCI function with `0000 -> 0002`, leaving memory decode
  enabled and bus mastering disabled at that point.
- VEGA20 kernel modesetting starts and BAR5 is mapped at `0xf0200000`,
  512 KiB.
- The driver reports `MCBP is enabled`, then repeatedly logs the mailbox
  acknowledgement warning.
- Neither report contains `[drm] Initialized amdgpu`; the checker output
  contains no KFD topology entry with `gfx_target_version=90006`.
- `/dev/kfd` and `renderD128` exist, but their presence alone does not
  establish a functioning KFD GPU or DRM device.
- Vulkan lists Mali-G610 via PanVK and llvmpipe only. Rusticl lists only its
  platform, with no radeonsi device.
- `rocminfo` is unavailable as expected for this headless image because the
  manifest explicitly says no ROCm payload was included.

The log confirms MCBP is enabled but does not contain the new kernel
`SR-IOV diagnostic` line. Consequently, the false-VF/all-ones-register
explanation remains unproven. BAR5 being mapped is not proof that reads at
offset `0x3794` return a live register value.

### Current branch and validation

The current diagnostic branch is
`fix/rk3588-mi50-firstboot-diagnostics`. Its latest code-bearing
implementation snapshot is
`e7c4e3c8d31ee4a27ec252bd9a38a2aab3ca3c71`. The subsequent branch changes
recorded during this report review are documentation-only updates to
`TESTING.md` and `docs/HARDWARE-TESTS.md`; there is no code divergence from
the tested implementation snapshot.

Exact implementation-snapshot standard CI run
[52266960471](https://github.com/HelaFaye/mi50-arm/actions/runs/52266960471)
passed all four required jobs: standard checks, ARM64 QEMU discovery/KFD
service paths, ARM64 AMDGPU object compilation, and native ARM64 Resolute
customizer. The subsequent documentation-only branch head also passed its
then-exact standard CI run
[52870815771](https://github.com/HelaFaye/mi50-arm/actions/runs/52870815771).
Supplemental gfx906/libdrm compile run
[52870815764](https://github.com/HelaFaye/mi50-arm/actions/runs/52870815764)
passed its compile jobs; the self-hosted physical-MI50 job was skipped.

The one-shot local image builder requires successful standard CI for the exact
selected branch SHA, not merely for an ancestor. Therefore rerun CI on the
latest documentation-only branch head and wait for all four required jobs
before running the builder's `--check-only` preflight. These CI results do
not constitute a local Armbian image build or physical board qualification.

### Next steps

1. Run the documented one-shot local headless builder with
   `MI50_SOURCE_REF=fix/rk3588-mi50-firstboot-diagnostics` and
   `--check-only`. The preflight must establish Docker access, at least
   24 GiB RAM, 120 GiB free builder storage, at least six available build
   threads, the exact-tip CI evidence and all immutable source pins before
   component builds start.
2. Only after preflight passes, run the same orchestrator without
   `--check-only`. It builds and audits kernel, boot chain, firmware and the
   final image sequentially; it does not publish or upload the image.
3. Verify the resulting image manifest names the exact branch source commit
   and includes the staged diagnostic patch/helper hashes before writing it
   to the MicroSD card.
4. Boot once with the existing power/cooling sequence. Preserve the first
   report and use its summary plus `16-pci-vbios.json`,
   `18-bar5-probe.json`, and raw VF/MCBP lines to decide the next
   experiment. Do not enable PCI ROM sysfs, resize BARs, unbind/rebind,
   write registers, or flash firmware until that evidence has been reviewed.

### Text-only evidence when uploads are unavailable

The next report can be reviewed without uploading an archive. From the laptop,
mount the MicroSD root partition read-only and paste the following into the
project conversation after redacting host/network identifiers:

```bash
RUN=/mnt/mi50-card/var/log/mi50-bringup/latest
sudo cat "$RUN/summary.txt"
sudo python3 - "$RUN/results.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
m = d.get("source_manifest", {})
b = m.get("boot_chain", {})
print(json.dumps({
    "mi50_arm_commit": m.get("mi50_arm_commit"),
    "kernel_source_ref": m.get("kernel_source_ref"),
    "armbian_commit": m.get("armbian_commit"),
    "u_boot_commit": b.get("u_boot_commit"),
    "rkbin_commit": b.get("rkbin_commit"),
    "profile": m.get("profile"),
    "rocm_payload_included": m.get("rocm_payload_included"),
}, indent=2))
PY
sudo cat "$RUN/16-pci-vbios.json"
sudo cat "$RUN/18-bar5-probe.json"
sudo grep -E 'SR-IOV diagnostic|MCBP diagnostic|Initialized amdgpu|gfx_target_version|ring .*test|IB test|trn=2 ACK' "$RUN/06-dmesg.txt" | tail -100
```

If the output is lengthy, send the summary and the filtered source-manifest
excerpt first. The summary contains the run ID, board/kernel, PCI_COMMAND,
BAR/ReBAR state, kernel VF/MCBP lines, userspace BAR5 probe and check results;
the Python excerpt prints the immutable image source and boot-chain pins. The
two JSON files provide the structured PCI/VBIOS and isolated BAR5 results.
Do not send the proprietary `.rom` cache artifact.

## 2026-12-28 — first physical OPi5Plus/MI50 boot and next-image diagnostics

The first physical boot enumerated MI50/Vega20 at `0000:03:00.0 [1002:66a1]`
behind an AMD PCIe switch. The topology report resolves the original link
warning: the RK3588 root port and the switch's upstream port both negotiated
Gen3 x4 (8 GT/s x4); the switch's downstream port and GPU endpoint negotiated
Gen4 x16 (16 GT/s x16). The endpoint link is not the RK3588 uplink.

The same boot report showed:
- PCI_COMMAND `Mem+` and `BusMaster-` (separate bits; BusMaster- alone is
  not evidence that CPU MMIO reads are inaccessible);
- BAR5 assigned at `0xf0200000`, 512 KiB, while BAR0 requested 16 GiB and
  BAR2 requested 2 MiB and both failed allocation;
- a 1 GiB prefetchable outbound window in the pinned RK3588 DTS. This is the
  configured window, not a proven absolute silicon/ATU maximum;
- AMDGPU entered VEGA20 KMS probe and mapped BAR5, then reported MCBP enabled
  and recurring `trn=2 ACK should not assert! wait again !` / mailbox
  callbacks. No `[drm] Initialized amdgpu` completion or KFD gfx906 topology
  node was present in the supplied report filter (the `/dev/kfd` node existed);
- VBIOS identity and `resource0_resize` capability mask were not captured;
  the first report did not contain the raw `mmRCC_IOV_FUNC_IDENTIFIER` value.

The pinned Linux 6.18.70 source confirms the VF/MCBP coupling: a set bit 0 in
`mmRCC_IOV_FUNC_IDENTIFIER` marks a VF, and `0xffffffff` also sets bit 0;
`amdgpu_device_set_mcbp()` then forces MCBP on for a detected VF, even if
`amdgpu.mcbp=0` was selected. No all-ones register read has yet been observed.

The exact Vega20 address is now verified against the pinned headers:
`NBIO_BASE__INST0_SEG2 = 0x0D20`, plus `mmRCC_IOV_FUNC_IDENTIFIER = 0x00C5`
(`BASE_IDX 2`) gives dword register index `0x0DE5`, byte offset `0x3794` in
BAR5. Linux's ReBAR capability mask uses bit 0 = 1 MiB; **bit 8 = 256 MiB**.
The numeric value written to the sysfs size selector for 256 MiB is `8`,
which is distinct from the capability-mask bit.

The diagnostic branch
[`fix/rk3588-mi50-firstboot-diagnostics`](https://github.com/HelaFaye/mi50-arm/tree/fix/rk3588-mi50-firstboot-diagnostics)
now:
- stages `0002-amdgpu-log-vega20-sriov-detection.patch` beside the existing
  GTT coherency patch in Armbian's actual `rockchip64-6.18` kernel archive;
- audits the diagnostic patch's canonical/staged SHA-256, reverse-check
  against the built kernel source, Armbian patch-application log marker, and
  `amdgpu_virt.o` plus `amdgpu_device.o` compile markers;
- installs `scripts/mi50-bringup-pci.py` in the target rootfs; it captures
  PCI_COMMAND, BAR resources, ReBAR masks, VBIOS sysfs version, PCI ROM
  presence metadata, and the cached `amdgpu_vbios` debugfs ROM. If debugfs is
  unmounted it attempts a read-only mount, records mount state, and never
  falls back to a writable mount;
- parses the kernel's raw SR-IOV and MCBP diagnostics and writes a protected
  `/var/log/mi50-bringup/<run-id>/` report automatically from systemd;
- fsyncs the PCI/kernel/VBIOS baseline before `check-mi50.sh`, Vulkan/ROCm
  runtime commands and the final isolated BAR5 userspace read;
- restricts the optional userspace MMIO probe to the derived BAR5 offset
  `0x3794` and records timeout/signal/all-ones/live-value outcomes without
  retrying.

The collection path does not enable or read the PCI ROM sysfs attribute,
write PCI config, resize a BAR, or flash a VBIOS. Cached debugfs BIOS reads
are read-only and limited to 2 MiB + 1 byte for size detection; the helper
does not trust inode `st_size`, which can be zero for `debugfs_create_blob()`.
No interactive command is required on the board to trigger the collection.

Validation history:
- Earlier exact-head run `52258418224` completed successfully for standard
  checks, ARM64 QEMU discovery, the Linux 6.18.70 ARM64 AMDGPU object compile
  and the Resolute ARM64 customizer. This run predates the integrated image
  staging/collector additions below; it is not evidence for the current head.
- Standalone pinned-source ARM64 patch-application/object compile run
  `52258014477` passed for `amdgpu_ttm.o`, `amdgpu_virt.o` and
  `amdgpu_device.o`.
- Synthetic PCI fixtures now cover ReBAR bit decoding, PCI_COMMAND bits, BAR
  inventory, cached VBIOS/PCIR parsing, debugfs zero-inode-size behavior and
  the 2 MiB + 1 byte read cap, PCI ROM metadata-only policy, and isolated BAR5
  live/all-ones reads. They run in x86 checks and ARM64 QEMU.
- Exact-head run [52265721063](https://github.com/HelaFaye/mi50-arm/actions/runs/52265721063)
  on code head `a5881701c8e06f8015512a181b29f8906ce86b43`: standard checks
  passed, the Resolute ARM64 customizer passed, and the pinned Linux 6.18.70
  ARM64 AMDGPU object compile passed. The ARM64 QEMU discovery/service-path
  job was still in progress at the last status check.
- The later cached-ROM content-length fix and its tests are in code head
  `01808bf21c5a9c37b65160983064e8de9c762edc`. Exact-head CI run
  [52266801412](https://github.com/HelaFaye/mi50-arm/actions/runs/52266801412)
  and gfx906 compile workflow [52266801546](https://github.com/HelaFaye/mi50-arm/actions/runs/52266801546)
  were queued at the last status check. Earlier runs are left untouched.

State when this 2026-12-28 entry was written: no new Armbian kernel/image
build had been recorded, and no BAR resize or VBIOS operation had been
performed. The exact-head CI gate was still pending at that point. The
2026-12-30 handoff above supersedes that CI status and records the later
dashboard photograph; it does not establish which source commit produced the
photographed image or qualify a post-change physical boot. PR #31 remains
untouched.

## Bugs found by this testing (all fixed)

1. **ROCm needs `HSA_USERPTR_FOR_PAGED_MEM=0` on non-coherent hosts.**
   libhsakmt allocates queues, signals and host memory as cached userptr pages,
   which the kernel patch can't cover. The earlier docs said ROCm didn't use
   that path, which was wrong. `rocm-env.sh` now sets the variable.
2. **Armbian:** stock rockchip64 kernels don't build amdgpu. The earlier advice
   to "append" to `userpatches/linux-rockchip64-edge.config` would have replaced
   the whole kernel config. This is now an extension, and it also enables the
   memory-hotplug options that SVM depends on.
3. **ROCm build:** clr needs `libgl-dev`.
4. **ROCm build:** `hip::host` links compiler-rt builtins, so LLVM now builds them.
5. **ROCm build:** hipcc looks for clang in `$ROCM_PATH/lib/llvm`, so the script now creates that link.
6. **ROCm build:** Tensile looks for `amdclang++`, so the script now creates the symlinks, and the rocBLAS stage has hipcc on its PATH.
7. `rocm-env.sh`: added `HIP_PLATFORM=amd`, fixed quoting, and dropped the unneeded `llvm/lib` from `LD_LIBRARY_PATH`.
8. `check-mi50.sh`: small BARs were reported as "0 MiB"; it now reads coherency from the DT, falls back to `/proc/config.gz`, reports an exit status, and can be tested.
9. `build-llamacpp.sh`: no longer aborts on distros without apt, and clones shallow.
10. Docs: `rocm-smi` isn't built, so power capping now uses sysfs; ACPI `preserve_config` blocks BAR resizing; amdgpu's own BAR-resize behaviour is described; the ROCm verify example now checks for errors (`tests/hip-smoke.hip`).

## Still needs the real hardware

In order:

1. Does the MI50 enumerate over the OCuLink link, at Gen3 x4?
2. Does BAR0 fit in RK3588's window, or does the resize step in `docs/HARDWARE.md` work?
3. Does amdgpu probe and pass its ring/IB tests **with** `patches/0001`? (Comparing with and without it is the key experiment.)
4. Vulkan: `scripts/gpu-parity.sh` (every operation matches the CPU), then `llama-bench` on a real model.
5. ROCm: `tests/hip-smoke.hip`, `scripts/gpu-parity.sh -b ROCm0`, then `llama-bench` with the HIP build.
6. The Proxmox LXC sharing in `docs/PROXMOX.md`.
7. A native build of the ROCm script on the board (time and RAM).
8. `scripts/arm-cpu.sh` on the real board: the A55/A76 capacities and feature lists it reads.
   Then `scripts/cpu-threads-bench.sh` on a real model, CPU only and with `-ngl 99`: do every core, or the longer spin, beat the four A76 cores?
9. mx-llama.cpp (`LLAMA_FORK=mx`): builds against the self-built ROCm, then passes `gpu-parity.sh`.

CI (`.github/workflows/ci.yml`) reruns shellcheck, the fake-sysfs tests and
the patch-applies check on every push.


## 2026-12-11 — preserve rocminfo diagnostics

The read-only `scripts/check-mi50.sh` diagnostic previously piped `rocminfo`
through `grep | head` without preserving its exit status. A KFD/HSA failure
could therefore disappear from the report even when the MI50 was visible in
`lspci`.

The probe now reports the exact exit status, prints stderr/stdout when
`rocminfo` fails, requires a `gfx906` name and `GPU` device type in the same
agent block, sets `HSA_USERPTR_FOR_PAGED_MEM=0`, and unsets
`HSA_OVERRIDE_GFX_VERSION` so a compatibility masquerade cannot identify
the physical card. Regression fixtures cover a healthy gfx906 agent, a
nonzero KFD failure, a zero-exit/no-GPU result, and a false positive where
`gfx906` appears in a CPU agent while another agent is a different GPU.
These checks test diagnostic behavior only; they do not establish physical
amdgpu/KFD operation.

The underlying host failure is still undiagnosed until the updated script is
run on the Orange Pi/MI50 host and its complete output is inspected.


## 2026-12-13 — selective HSA ABI and TheRock experiment integration

The experimental gfx906 HSA shim now declares the ROCR 6.3.3 status-code values
and queue enum/field width consistently with the pinned public headers, and
asserts queue, AQL packet, and descriptor sizes/offsets at compile time. The
host-side static regression suite checks those declarations and guards the
TheRock builder against dirty/untracked source before its pinned checkout.
The TheRock source audit is a separate PR/main workflow; the expensive native
ARM64 build remains manual-only.

**Not yet performed:** a native TheRock 10.3.0 build, a complete ELF/ABI audit
against the Resolute rootfs, deployment into the image, or physical Orange Pi
5 Plus + MI50 runtime validation. The TheRock branch remains experimental and
must not replace the ROCm 6.3.3 production baseline.

## Merged integration evidence — 2026-12-13

PR [#10](https://github.com/HelaFaye/mi50-arm/pull/10) merged the selective
gfx906 HSA ABI and isolated TheRock ARM64 experiment into `main` at
[`c45306f`](https://github.com/HelaFaye/mi50-arm/commit/c45306f63cab68b2b09ef789f3333641fde55dc7).
The merged PR head was `7d2a83ce26c89749234ac67150dacf28ce6f454c`.

All three exact-head workflows passed:

- Standard MI50 CI:
  [49094953971](https://github.com/HelaFaye/mi50-arm/actions/runs/49094953971).
- gfx906 compile checks:
  [49094953950](https://github.com/HelaFaye/mi50-arm/actions/runs/49094953950).
  x86-64 and AArch64 compile/CTest checks passed, as did pinned ROCm 6.3.3
  gfx906 HSACO generation and the bitsandbytes HIP backend build.
- TheRock ARM64/gfx906 source audit:
  [49094953897](https://github.com/HelaFaye/mi50-arm/actions/runs/49094953897).

The full self-hosted MI50 ROCm/PyTorch/bitsandbytes hardware job was skipped.
The native TheRock 10.3.0 ARM64 build, dependency/ELF audit against the
Resolute rootfs, image packaging, physical Orange Pi 5 Plus boot, and physical
MI50/KFD/HIP runtime validation have **not** been performed. ROCm 6.3.3
remains the production image baseline; this merge adds an isolated experiment,
not a replacement.


## Cross-BLAS and Resolute image evidence — 2026-12-17

The native ARM64 `scripts/build-rocm-aarch64.sh` build remains distinct from
the x86_64-to-AArch64 cross-build in `scripts/build-rocm-arm64-cross.sh`.
The latter now includes the pinned `blas_fetch`, `msgpack`,
`hipblas_common`, `rocblas`, `hipblas`, and `blas_verify` stages.
The five external source revisions are locked in the build script; source
HEAD and clean-tree checks run both during fetch and again when a build resumes
at an individual consumer stage.

A full cross-BLAS build on 2026-12-15 from source commit
`05128d80d8967e26476ce21b70e8893e807d5675` completed all five stages and
the final verification. It produced AArch64 `librocblas.so.4.3` and
`libhipblas.so.2.3`, 211 Tensile library files (129 MB), 113 AMDGPU code
objects identified as gfx906, and 101 installed AArch64 host ELF objects
(112 with resolved dependencies) passing the Noble ABI ceilings. This
build record is tied to that source revision; it is not evidence for later
source revisions without a provenance-matched rebuild.

A Resolute Orange Pi 5 Plus image was then built locally on 2026-12-16 from
MI50 source commit `c8b41948f7bcdec9daa4185610da60b3ea7b95c2`. Its read-only
audit against the mounted image rootfs passed for **225 ELF objects,
723 dependency edges, and 2,444 GNU symbol-version requirements**. All
`/opt/rocm` symlinks were contained and resolved, the AMDGPU module was
present at `/lib/modules/6.18.67-current-rockchip64/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko`,
and GPT, root partition and Armbian image checksum checks passed.

Artifact hashes for that image:
- Raw image SHA-256: `fc3e526661dedcc217cdf988cd7785d409227adea62d662dbd1ddaa44e696d76`.
- Zstandard image SHA-256: `d577cde563bb6a0317e395d94e3ab07694258bd74f6b9ab4cfd6d0c23e7776ac`.

The image report classifies it as **alpha 70/100, hardware untested**. These
image results apply to the recorded `c8b41948` source revision; the image
must not be described as built from a later merge commit.

The ARM64 QEMU discovery and power-cap workflow passed on PR head
`2b19bb4ba4f7807e9d5035de25bb7f0ae7de9819` in run
[49966183529](https://github.com/HelaFaye/mi50-arm/actions/runs/49966183529),
job [154013037443](https://github.com/HelaFaye/mi50-arm/actions/runs/49966183529/job/154013037443):
**17/17 discovery checks and 7/7 power-cap sysfs scenarios passed**.
It runs in an ARM64 Ubuntu container through QEMU user-mode emulation. The
PCI/sysfs tree, `lspci`, `dmesg`, and `rocminfo` are synthetic fixtures
or mocks; power-cap writes are confined to temporary fake sysfs files. This
validates discovery paths and the boot-time cap script's behavior, not a full
QEMU system boot, board device-tree behavior, physical PCIe enumeration,
amdgpu/KFD binding, or GPU execution.

Still outstanding: booting the exact image on the Orange Pi 5 Plus, observing
the physical MI50 at the RK3588 PCIe sysfs BDF, confirming BAR allocation and
amdgpu/KFD initialization, and running HIP smoke/parity/inference workloads.
Keep the current image labelled alpha / hardware untested until those
hardware gates pass.


## 2026-12-21 — synchronized integration candidate

MI50 PR #23 branch `integration/all-open-prs-20261219` was forward-synchronized with current `main` at `c3a8d3bb6f95feec85cb4f10cab3ee57c56a7cd1` using a two-parent merge commit. The integration candidate's previous first parent was `36816d5144301c821e47dd8d0d74e337eb2a2c60`; the new exact head is `4f5fdf89ffc3a26a78b0dd2fbba57714d1ae79de`. Compare against current `main`: 106 commits ahead, zero behind. No image release, production `main` update or physical hardware test was performed by this sync.

Exact-head CI triggered on 2026-12-21:
- Standard CI [#50766024983](https://github.com/HelaFaye/mi50-arm/actions/runs/50766024983): in progress at this update.
- gfx906 compile checks [#50766024998](https://github.com/HelaFaye/mi50-arm/actions/runs/50766024998): in progress at this update.
- Published Resolute disk-image RK3588 QEMU boot [#50766024989](https://github.com/HelaFaye/mi50-arm/actions/runs/50766024989): in progress at this update.

The immediately preceding exact-image QEMU run [#50524359016](https://github.com/HelaFaye/mi50-arm/actions/runs/50524359016) verified the published raw image SHA-256 and preserved the pristine image, then observed ROM/SPL, TF-A, U-Boot, `/boot/boot.scr`, kernel/initramfs/DTB loading and `Starting kernel`. It produced no Linux userspace/login marker within 1,500 seconds. U-Boot's EFI `mmc 1` probe failure was recovered by the boot script; this is not an image-read failure. The outcome is an unresolved emulator/kernel handoff, not a physical boot result.

Keep the image alpha/hardware-untested. The physical 3/3 Orange Pi cold-boot gate, MI50 PCIe/BAR allocation, AMDGPU/KFD, HIP parity and inference remain outstanding and separate.


## 2026-12-27 — local headless MI50 build orchestration

The former `.github/workflows/mi50-headless-bringup.yml` was retired because
its four build stages required a repository self-hosted runner and the
repository had none configured. Manual run
[#3](https://github.com/HelaFaye/mi50-arm/actions/runs/52102294078) was pinned
to `6fa1dfe51b107de60c3aadbc65df94ae3a27462b`: its input-validation job passed,
but kernel job 161105906820 remained queued with `runner_id: 0`. The
Settings → Actions → Runners page explicitly showed “There are no runners
configured.” No component build, component audit, image build, or publication
occurred.

The replacement is `scripts/run-mi50-headless-bringup-local.sh`. It resolves
the latest commit of the selected branch (default `main`), creates/reuses a
clean detached source snapshot under the builder root, reads that snapshot's
immutable `armbian/config/mi50-bringup-source-pins.env`, and verifies the
standard `ci.yml` workflow passed for the exact source SHA. It then runs the
existing Armbian kernel, boot-chain, firmware, and image helpers sequentially
on one local host. No self-hosted Actions runner, third-party Actions app, or
paid compute is required.

The local CI-evidence gate requires successful exact-commit results for:
- `checks` (including shell/static contracts and the headless build tests);
- ARM64 QEMU discovery/KFD ABI and Resolute support tests;
- ARM64 AMDGPU TTM object compilation against Linux v6.18;
- the native ARM64 Resolute image customizer test.

The gfx906 compile workflow is not a prerequisite because the headless image
contains no ROCm userspace. Inspection of the successful standard CI and gfx906
runs found no uploaded reusable workflow artifacts. Their results are
pass/fail evidence, not downloadable kernel/boot-chain/image payloads. The
standalone `amdgpu_ttm.o` compile result is not reused as an Armbian kernel
package: the actual package must be built with the pinned Armbian profile,
configuration, and patch stack. The CI run and required job IDs are written
to `ci-evidence.json`, hashed into the final image manifest, and included in
the local report.

The local launcher preflights x86-64 Linux, at least 24 GiB RAM, 120 GiB free
builder storage, Docker/containerd storage, and loop-mount/sudo access. It has
a `--check-only` mode. The build remains local-only: it does not create a
GitHub Release or send artifacts to an external destination. Its first
successful run will measure actual peak storage and stage timings; those
measurements remain unknown until the user runs it.

Free-CI baseline used when designing the gate:
- Standard CI [#52148247913](https://github.com/HelaFaye/mi50-arm/actions/runs/52148247913)
  on `09bff6e6610f0e03902c9ef9564196005a321129`: completed successfully,
  including the four required jobs.
- gfx906 compile [#52148247953](https://github.com/HelaFaye/mi50-arm/actions/runs/52148247953)
  on the same commit: completed successfully. It is informational for this
  headless image and is not a gate.
- The first local run was started on 2026-12-27 using builder root
  `/run/media/hela/19c7eeb5-52f1-4c37-8483-e37745655fc7/mi50-builder`.
  The exact-source CI-evidence gate passed, and the component helper cloned
  Armbian at `3342199060c4d79079e2bca39b31ef089697429a` and staged the
  headless profile. It stopped before invoking the kernel build because plain
  `git apply --check` rejected the zero-context Docker `.tmp` patch. No
  kernel, boot-chain, firmware package, or image was built. The user's existing
  source snapshot and staged Armbian checkout are preserved; do not delete or
  clean them to recover from this pre-build failure.
- The zero-context patch was fixed in commit
  `a193b3ee1e448be2e973ae240483fdebfb8884ac`. Standard CI run
  [#52158494372](https://github.com/HelaFaye/mi50-arm/actions/runs/52158494372)
  passed all four required jobs, including the regression that exercises
  normal apply/check/reverse against an exact excerpt from the pinned Armbian
  source.
- No physical Orange Pi 5 Plus boot or MI50 GPU qualification is implied.

The standard `ci.yml` workflow now runs
`tests/test-mi50-headless-ci-evidence.py` to cover successful evidence,
wrong-SHA rejection, pending/failed jobs, mismatched job SHAs, and refusal to
overwrite prior evidence. `tests/test-mi50-headless-bringup-ci.py` validates
the local orchestration, immutable pins, sequential component audits, and
manifest/evidence binding.


### 2026-12-27 — first local build attempt: patch-application blocker

The local preflight passed on source commit `e974f24de0e050d130b8ac3c98c296206d11502d`
with 30 GiB RAM and 125 GiB free builder storage. Standard CI run
[#52153978137](https://github.com/HelaFaye/mi50-arm/actions/runs/52153978137)
passed all four required jobs and its exact-SHA evidence was written locally.

The first local component stage cloned the pinned Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a`, staged the headless profile,
then stopped at the Docker `.tmp` compatibility patch's
`git apply --check`. The target source line was identical to the patch's
old line; the hunk had zero context, which ordinary `git apply` rejects by
default. No component compilation or image assembly began.

The fix adds the surrounding lines from the pinned Armbian
`lib/functions/host/mountpoints.sh` excerpt and a regression that initializes
a temporary Git checkout, checks/applies/reverse-checks the patch using
ordinary `git apply`, then verifies the original fixture is restored. The
regression is part of standard `ci.yml`; it must pass on the revised PR head
before the local build is retried. The previous source snapshot and generated
Armbian checkout under the builder root are retained and must not be removed
as a cleanup shortcut.


### 2026-12-27 — second local build attempt: readonly firmware pin blocker

The corrected source revision `a193b3ee1e448be2e973ae240483fdebfb8884ac`
passed `--check-only` with 30 GiB RAM and 194 GiB free builder storage.
Standard CI run
[#52158494372](https://github.com/HelaFaye/mi50-arm/actions/runs/52158494372)
passed all four required jobs and its exact-source evidence was accepted.

The local kernel-stage invocation successfully applied the context-anchored
Armbian `.tmp` patch, mounted its dedicated scratch filesystem, entered the
Armbian Docker build, and staged the headless profile. Armbian then stopped
while sourcing `userpatches/config/sources/families/rockchip-rk3588.conf`:
`ARMBIAN_FIRMWARE_BRANCH` had already been declared readonly by
`do_main_configuration()` in the pinned framework before userpatch family
configuration was sourced. The family override's attempt to redeclare that
variable caused the shell to exit before kernel compilation began. No kernel
package, boot-chain artifact, firmware package, or image was produced.

The correction removes `ARMBIAN_FIRMWARE_BRANCH` from the family override
and passes its immutable `commit:<sha>` value as an early `compile.sh` CLI
parameter for kernel, U-Boot, firmware, and final-image commands. Armbian's
pinned CLI parses and applies key/value parameters before the readonly
declaration and carries those parameters into its Docker relaunch. The
component auditor now verifies the selected pin in each Armbian build log.
A regression sources an exact fixture of the pinned readonly declaration
followed by the real family override, proving that the early value survives
without a readonly-variable error.

The failed run's source snapshot, Armbian checkout, staged files, logs, and CI
evidence are retained under the builder root. Do not delete or clean them as
a recovery shortcut. The next MI50 source SHA receives its own isolated
Armbian checkout. No physical board/GPU qualification is implied.


### 2026-12-27 — first kernel build and linked-worktree audit failure

The exact-source preflight passed for MI50 source commit
`cc82aff216c9cce86785b89d571647857ef26104`, with 30 GiB RAM and 193 GiB
free storage. Standard CI run
[#52160481115](https://github.com/HelaFaye/mi50-arm/actions/runs/52160481115)
passed all four required jobs.

The local Armbian kernel build then completed in approximately 72 minutes,
producing the Linux 6.18.70 kernel package set, including the RK3588 DTB and
headers. The component audit recorded seven successful preliminary checks,
then stopped in source discovery with:
`FileNotFoundError: Expected exactly one checkout for
https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git@faea3d7...`.
It failed before package auditing, artifact recording, and stage attestation.
No boot-chain, firmware, or image stage started.

The source marker inspection confirmed an Armbian linked worktree whose
`.git` file points to `cache/git-bare/kernel/.git/worktrees`. The checkout
is root-owned because Armbian ran inside Docker; Git refused host-user
inspection under its dubious-ownership protection. The auditor has been
corrected to use invocation-scoped `safe.directory`, verify the pinned
`HEAD`, and constrain linked-worktree common directories to Armbian's
`cache/git-bare` tree. Kernel/U-Boot source URLs remain independently tied to
the recorded build log or package metadata. A synthetic regression covers a
bare-cache worktree without an `origin` remote.

Preserve the failed run and all generated artifacts. The next action is to
run the corrected audit against the retained kernel build output, then create
the kernel attestation only after every source, configuration, and package
check passes. Do not rerun the kernel build merely to work around an audit
discovery error. This result is a software build only; physical Orange Pi 5
Plus boot and MI50 qualification remain untested.

### 2026-12-27 — kernel audit recovery: output paths and evidence sources

The retained first kernel build produced the Linux 6.18.70 package archive at
`output/packages-hashed/kernel-rockchip64-current_*.tar`, with individual
Debian packages in `output/debs/`. The previous auditor incorrectly searched
`cache/packages-hashed/`. The corrected auditor searches the output paths
first and keeps the cache path only for older layouts.

The kernel worktree is an Armbian linked worktree backed by
`cache/git-bare/kernel/.git` and has no `origin` remote. The exact source
commit is verified from its worktree HEAD. The pinned Armbian framework's
source-selection code, the RK3588 family's immutable
`KERNELBRANCH=commit:<sha>`, and the framework's stable-tree URL default
bind that checkout to the declared source pin; the audit no longer requires
a URL string that is absent from Armbian's console log.

The exact GTT patch must reverse-check cleanly against the kernel worktree.
The preserved raw `kernel/command.log` must record both application of the
GTT patch and compilation of `amdgpu_ttm.o`. The final image gate reads these
results from the stage-gated, hash-bound kernel audit report.

The auditor inspects ARM64 Debian packages by invoking `dpkg-deb` inside
a Debian Trixie Docker container. It mounts the package input read-only and
the temporary extraction directory read-write, running as the host UID/GID.
The Arch host does not need `dpkg` or `dpkg-deb` installed.

Recovery must use the preserved kernel artifacts and logs, write a new audit
report, and leave the original failed reports untouched. Only create a kernel
stage attestation after all source, patch, package metadata, configuration,
and AMDGPU module checks pass. The boot-chain stage remains blocked until
that attestation is validated.

### 2026-12-27 — retained kernel audit passes; six-thread policy for remaining stages

The preserved Linux 6.18.70 kernel build completed in approximately 72 minutes.
After correcting the GTT patch path in the auditor, the new report
`kernel/audit-recovered-v3.json` passed all 21 checks. The canonical patch in
`patches/` and Armbian's staged `userpatches/kernel/archive/` copy have matching
SHA-256 hashes, and the staged patch reverse-checks cleanly against the built
kernel source. The original reports and build output remain preserved.

The initial kernel compile used four threads. From the boot-chain and firmware
stages onward, the component runner and final-image runner default to six
threads and reject a lower setting or a request above the host's online logical
CPU count. `MI50_BUILD_THREADS` can raise the count. The selected thread count
is recorded in each component audit and attestation; the stage gate preserves
the already-completed four-thread kernel but requires at least six for
boot-chain and firmware. The final image manifest records its thread count.

`MI50_ARMBIAN_BUILD_ROOT` allows the later stages to reuse the existing pinned
Armbian checkout under `ArmbianOPi5P/` rather than creating a duplicate checkout
for a newer MI50 orchestration-script commit. Both component and image runners
still verify the Armbian origin, exact framework commit, and tracked-file state.

The exact-head standard CI gate was queued while the GTT audit correction was
being checked. No boot-chain, firmware, or image stage should start until the
latest source head's four required standard-CI jobs have passed and the kernel
stage has a valid attestation. Physical Orange Pi 5 Plus and MI50 qualification
remain untested.

The staged attestation now separates `mi50_arm_commit` (the original platform
source identity) from `builder_commit` (the exact runner revision that built the
component). This permits a preserved kernel built from the earlier commit to
remain in the same audited run while boot-chain and firmware use the corrected
six-thread builder revision. The image stage resolves the kernel audit report
through the hash-bound kernel attestation rather than assuming its filename is
`audit.json`.

### 2026-12-28 — guarded local resume of the retained kernel build

The recovered kernel audit at `kernel/audit-recovered-v3.json` passed 21/21
checks, including byte-identical canonical/staged GTT patch hashes and a clean
reverse-check against the built Linux source. The kernel artifacts remain the
original Linux 6.18.70 output; no kernel rebuild was started.

Added `attest-mi50-bringup-component.py` to create a stage attestation from an
already completed passing report. It binds the source, builder and auditor
commits separately; the run and runner identity; source-pin hash; thread count;
and SHA-256/size of the audit report, build log and every package artifact.
It refuses failed reports, changed artifacts and an existing attestation. A
regression test exercises successful creation and verifies that a second
attempt cannot overwrite the attestation.

The local launcher now supports `--resume`. It still gates on successful
standard CI for the current exact branch head, requires the original run ID,
platform source SHA, existing run directory and existing pinned Armbian
checkout, and validates the retained kernel attestation before resuming. It
refuses existing boot-chain, firmware or image stage data. Component stage
directories are created only after resource, thread-count and prior-attestation
preflight checks succeed. Boot-chain, firmware and image builds default to six
threads and record that selection in their audit/attestation or image manifest.

The current branch head's standard CI is still queued. No new local component
build has started. Once its required four jobs pass, use the documented
`--resume --check-only` preflight followed by `--resume`; the kernel stage will
be verified and reused, while only boot-chain, firmware and image are built.
Physical Orange Pi 5 Plus and MI50 qualification remain untested.

### 2026-12-27 — first boot-chain build: effective U-Boot source mismatch

The local boot-chain Armbian/Docker command successfully compiled and packaged
U-Boot, but its audit failed 6 of 14 checks. The packaged metadata reported
upstream `u-boot/u-boot` revision
`127a42c7257a6ffbbd1575ed1cbaa8f5408a44b3` at `tag:v2026.01`, not the
required Radxa U-Boot commit
`39cd993e5d6296635438e84f4576b3a9bf76f86e`. The package also lacked
`idbloader.img` and `u-boot.itb`. The missing optional `tee-os` Binman
blob was a warning only and was not the audit cause.

Inspection of pinned Armbian commit
`3342199060c4d79079e2bca39b31ef089697429a` established that the
Orange Pi 5 Plus board's `post_family_config` hook changes current builds
to upstream U-Boot `v2026.01` after the MI50 family override is first read.
It also replaces the expected boot scenario and unsets the family SPL
post-processors. A late MI50 hook now runs after that board hook, restores
the core RK3588 family configuration and SPL post-processing functions, and
reselects the pinned Radxa source/ref plus `spl-blobs` scenario.

The corrections are committed on `feat/local-headless-bringup`:
`90f97da6b5f27c4c011e47da635286b801aecc21`,
`1341345d2f372c8418c2d281257a6b29e3c097f4`,
`8db75a3997bb977de99a603a40be086bf4da0509`, and regression commit
`79a36fe389699a1797cbf1cd28bbaf3ab89f4971`, migration commit
`06865e793ba177dce94cfb62a0ac6644667eaf46`, legacy fixture commit
`d28f991c67c49c91e93ce61fa2514d74466da785`, and migration regression commit
`93754c3642417d25543f86e611bd6ab9dfe51fce`,
`63aed414de3f793df0a3e7cebdb6b6c38b870ecb`,
`5cf52a01665c4fc8510e450ae80dccf189fcdb50`,
`c367179044593994afe697dd88be76e6c8d1f2ae`,
`2b882b408af4e7bee8436f1e311008ddc44efa7c`, and
`3dbbf09e01990618bb162da528906d025c532f11`. The hook regression models
the board hook before the late MI50 hook and checks that Radxa source pins,
the SPL artifact target pair, and the restored writer functions are effective.
The staging-helper regression executes the actual extracted shell function:
the exact prior family file is upgraded, while unknown or locally modified
staged content is rejected and remains unchanged. The legacy fixture's
SHA-256 is `87bf3350cf39e028c05e86ff05dab463eaa52641e29121e0e2ce5f0dab74dd92`.

Local validation on the x86-64 Arch builder then completed successfully:
the exact branch snapshot `bc5e45020af0a11f574bc3cdbe093b2fc2399625` was
clean, the shell syntax check passed, and both
`tests/test-mi50-headless-bringup-ci.py` and
`tests/test-mi50-headless-ci-evidence.py` passed all checks. The preparation
helper migrated the already-staged family override after its SHA-256 matched
the exact legacy fixture, and successfully restaged the headless profile and
image provenance. This was staging and regression validation only; no new
Armbian component build was started. The first next step is to re-audit the
retained kernel package/logs in a fresh run directory using the new builder
commit, create a new kernel attestation, and verify the kernel stage gate
before starting the six-thread boot-chain build.



Failed run evidence is retained at
`mi50-bringup-runs/local-20261227T195950Z-1619137-1-cc82aff216c9cce86785b89d571647857ef26104/bootchain`.
Preserve it unchanged. Start the corrected attempt under a new immutable
source snapshot and new run ID/run directory. Re-audit and re-attest the
already-built kernel output against the new builder commit; do not spend
another kernel build unless the audit establishes a real kernel issue. Only
after the new boot-chain audit and attestation pass may firmware and image
stages proceed. User authorized bypassing the failed exact-head CI gate for
this local build; that authorization does not waive component audits,
attestations, provenance checks, or physical-hardware qualification. No
firmware package, final image, physical RK3588 boot, or MI50 GPU runtime
qualification has yet passed.
