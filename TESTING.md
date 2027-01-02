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
| `check-mi50.sh` | `tests/test-check-mi50.sh`: 14 synthetic hardware fixtures covering a healthy MI50, BDF/vendor mismatches, KFD/rocminfo failures, false-positive agents, BAR/VBIOS, VFIO, coherency, ring failure and no GPU; plus explicit PCI-query and ROCminfo environment assertions | 17/17 on x86_64 and ARM64 userspace under QEMU; sysfs and hardware commands are mocked, not a system-image boot |
| `mi50-set-power-cap` | `tests/test-mi50-power-cap.sh`: synthetic PCI sysfs and hwmon fixtures for matching MI50, unrelated GPUs, absent device, missing power-cap attribute, min/max rejection, disabled setting, and invalid configuration | 7/7 under ARM64 userspace via QEMU; file writes are confined to a temporary synthetic sysfs tree |
| `arm-cpu.sh` | `tests/test-arm-cpu.sh`: 9 cases on fake `/proc/cpuinfo` and capacity trees (RK3588, a mixed machine where only the fast cores have i8mm, a uniform Neoverse-V2 server, x86) and fake llama.cpp builds (portable, i8mm, ARMv8.6, native, missing) | 9/9 on x86 |
| `cpu-threads-bench.sh` | `tests/test-cpu-threads-bench.sh`: a stand-in `llama-bench` whose speed depends on threads, pinning and spin; fake RK3588 and uniform-core trees. Checks the setups, the masks, that the spin goes only to `+spin` runs (`GOMP_SPINCOUNT` for OpenMP builds, `--poll 100` otherwise), the reversed second round, the averages and the named winners, and the failure exits | 9/9 on x86 |
| `gpu-parity.sh` | `tests/test-gpu-parity.sh`: a stand-in `test-backend-ops` for a matching GPU, a mismatching one and a CPU-only build; plus a real `test-backend-ops` from llama.cpp b12242 on a CPU-only machine (exit 3, "no GPU backend") | 4/4; the real binary behaved as the stand-in |
| Host RADV preflight | `scripts/test-host-radv.sh` inventories and selects an integrated AMD RADV physical device, isolates llama.cpp Vulkan parity, and optionally probes QEMU VirtIO-GPU; `tests/test-host-radv.sh` uses mocked Vulkan/QEMU/llama.cpp fixtures | 9/9 local mock scenarios passed; no laptop GPU was used and actual Ryzen 7 7730U execution remains pending |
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


## 2026-12-27 — staged headless MI50 bring-up pipeline

A separate manual-only workflow defines four serial stages: kernel, boot
chain, full firmware, and final headless image. Each component stage runs the
pinned Armbian artifact command, retains its build log, and requires its own
component audit to pass before writing a SHA-256-bound attestation.
Downstream stages validate prior reports, package hashes, MI50 and Armbian
source commits, source-pin manifest digest, run ID/attempt, and hashed runner
identity. The firmware stage explicitly supplies both firmware refs because
Armbian's firmware-full artifact path does not load the board profile. Its
Armbian firmware source is fetched without checking out the selected revision;
the audit verifies the pinned commit object and exact `git archive`
invocation. Linux firmware is checked out at its pinned SHA.

PR [#30](https://github.com/HelaFaye/mi50-arm/pull/30) merged to `main` on
2026-12-27 as
[`9774a18138f35c9d14da9d0838f98688ae65f287`](https://github.com/HelaFaye/mi50-arm/commit/9774a18138f35c9d14da9d0838f98688ae65f287).
The workflow is active on the default branch (workflow ID `470198282`).
To dispatch manually, select `main` as the workflow dispatch ref.
Manual run [#3](https://github.com/HelaFaye/mi50-arm/actions/runs/52102294078)
was dispatched with `main` selected at source commit
`6fa1dfe51b107de60c3aadbc65df94ae3a27462b`. Its input-validation job passed.
The kernel job [161105906820](https://github.com/HelaFaye/mi50-arm/actions/runs/52102294078/job/161105906820)
remains queued with the exact labels `self-hosted`, `linux`, `x64`, and
`mi50-image-builder`; GitHub reports `runner_id: 0` and an empty
`runner_name`. On 2026-12-27, the repository **Settings → Actions → Runners**
page was inspected and explicitly displayed **“There are no runners configured.”**
The confirmed blocker is that no repository self-hosted runner is registered,
not that a kernel build is taking an unusually long time. No component build,
component audit, final image build, or image publication has started.

The maintainer has rejected operating a self-hosted runner. Do not
provision/register one or dispatch another run using this workflow. Run #3
cannot progress under its current `self-hosted` labels. A candidate
replacement is the managed Ubicloud `ubicloud-standard-16` runner
(16 vCPUs, 64 GiB RAM, 300 GiB disk), with all four stages sequenced as steps
in one ephemeral job to preserve the Armbian checkout and attestation identity.
This requires approval to install the provider's GitHub App and use billable
compute; its 16-vCPU standard rate is $0.010/minute with a $2.50 monthly
credit, while premium runners are enabled by default at a higher rate. No
provider integration has been authorized or made. See
[docs/MI50-IMAGE-CI.md](docs/MI50-IMAGE-CI.md) for the resource, timeout,
and artifact-storage analysis. Do not weaken build gates, publish an image,
or upload it to an external destination without explicit authorization.

Standard CI first failed at commit
`e1854d01e1e36bd433f8d66849ca32157fdbc96d` in run
[52102569735](https://github.com/HelaFaye/mi50-arm/actions/runs/52102569735)
because the documentation assertion no longer matched the escaped Markdown
code spans. The first correction, commit
`6414205e167f6f893a9e00135a11bd1ed400bbe0`, removed those escapes but run
[52142123010](https://github.com/HelaFaye/mi50-arm/actions/runs/52142123010)
still failed the same assertion because the wording used “selecting” rather
than the exact documented instruction “select `main` as the workflow dispatch
ref.” This update aligns the procedure with that assertion.
In run 52142123010, the native ARM64 Resolute customizer job passed; the QEMU
discovery/KFD and AMDGPU TTM jobs were still in progress at the latest
inspection. The docs assertion is the only failing step reported in the
`checks` job.

The gfx906 workflow for commit `6414205`,
[run 52142122985](https://github.com/HelaFaye/mi50-arm/actions/runs/52142122985),
had both x86_64 and ARM64 libdrm builds pass; gfx906 HSACO and bitsandbytes
HIP compilation was still in progress. The full self-hosted MI50
ROCm/PyTorch/bitsandbytes job was skipped. These checks do not prove physical
GPU execution.

The earlier merge-commit standard CI attempt encountered repeated HTTP 503
responses while retrieving the pinned Armbian `mountpoints.sh` for an
existing policy check. `tests/test-mi50-resolute-ci.py` now retries only
transient HTTP 500/502/503/504 responses with bounded backoff and has a
regression test confirming HTTP 404 is rejected immediately. That corrected
policy check passed in the standard CI run on `6fa1dfe`.

`tests/test-mi50-headless-bringup-ci.py` checks immutable source pins,
stage gates, workflow sequencing, documentation, and non-publication
contracts. The manual headless run remains the first real component build
attempt; component outputs and audits, final image, peak disk consumption,
and stage timings remain unmeasured. No physical Orange Pi 5 Plus or MI50
qualification is implied.


## 2027-01-01 — Ryzen 7 7730U host RADV validation

A separate host-side test track was added on branch
`docs/ryzen-7730u-radv-validation`. The helper
`scripts/test-host-radv.sh` captures non-invasive host inventory, identifies
an integrated AMD physical device using Mesa RADV, rejects ambiguity and
software/discrete-only candidates, and optionally builds llama.cpp in a
separate checkout and runs GPU-vs-CPU parity with
`GGML_VK_VISIBLE_DEVICES` restricted to the selected Vulkan index. It
refuses root execution and does not bind VFIO, change DRM permissions,
restart KWin, or alter GPU power settings. The optional QEMU probe inspects
VirtIO-GPU GL/Venus capabilities without starting a guest.

The mock regression suite `tests/test-host-radv.sh` passed 8/8 scenarios
locally using synthetic Vulkan-device lists and stand-in llama.cpp/QEMU
executables. Shell syntax checks passed. These are harness/regression results,
not execution on the laptop's Radeon GPU. The actual Ryzen 7 7730U RADV
inventory, hardware-backed llama.cpp parity, QEMU VirGL/Venus runtime, and
continued interactive KDE Wayland behavior under GPU load remain to be
observed on the laptop.

Keep this evidence separate from gfx906 code-object compilation and physical
Orange Pi 5 Plus + MI50 qualification. It must not satisfy MI50 ROCm/KFD,
PCIe/BAR/coherency, board boot, or GPU workload release gates.


## Host RADV integration readiness for the image/bring-up WIP

The host RADV work is intentionally maintained as an independent topic branch
and PR against current `main`; it is not stacked on the stale
`feat/local-headless-bringup` work-in-progress branch. At the time of this
audit, that WIP branch (PR #31) diverged from current `main` at
`d726bbe0bb03b419bb91cdadd6ecf048d5cb8758`: the WIP side has 140 commits
since the common base while current `main` has 25. PR #31 is still open as
a draft. Its CI workflow, `AGENTS.md`, `README.md`, and `TESTING.md`
overlap files touched by the host RADV work. Do not merge PR #41 into that
stale branch or replace those files wholesale.

When the bring-up WIP has caught up with current `main` and is ready to land:

1. Keep the WIP integration operation separate from PR #41. Preserve the
   current WIP branch/worktree and do not force-push or reset it as part of
   this work.
2. Integrate the WIP changes with current `main` using its own reviewed
   conflict-resolution and CI cycle first. This ensures the image pipeline,
   kernel/firmware changes, and local-builder contract have one settled base.
3. Then update PR #41 against the new `main` merge base. Preserve the WIP
   versions of shared files and reapply only the host RADV hunks: the
   ShellCheck argument and mocked-test steps in `.github/workflows/ci.yml`,
   the RADV evidence rule in `AGENTS.md`, the tooling rows in `README.md`,
   and the host evidence/integration notes in `TESTING.md`.
4. Keep `docs/HARDWARE-TESTS.md`, `scripts/test-host-radv.sh`, and
   `tests/test-host-radv.sh` as additive host-test content. Review the final
   diff for accidental loss of current bring-up, image, licensing, and
   provenance instructions.
5. Run `shellcheck`, both host RADV mock tests, the integration contract,
   the existing standard CI suite, and the gfx906 compile checks on the
   exact new PR head. Do not treat the gfx906 compile workflow as a host
   RADV runtime test.
6. Only after the new base is clean should the host RADV PR be merged. The
   laptop inventory/build/parity and QEMU guest-runtime checks remain a later
   user-host execution stage; the actual MI50 board gates remain separate.

The new `tests/test-host-radv-contract.py` guards the key integration points
so a future WIP catch-up that drops the helper, plan commands, evidence
boundary, or CI registration fails standard CI instead of silently losing
the host validation track.

This is an integration plan, not a claim that the WIP branch has been
synchronized or merged. Current branch status and CI are verified separately
from physical laptop/MI50 execution.


## 2027-01-01 — Ryzen host RADV exact-head CI follow-up

The host RADV helper's parity-log guard was restored after a truncated shell
conditional was detected by ShellCheck. The duplicate QEMU probe and duplicate
completion footer left by that truncation were removed. The root-refusal
assertion in the mock suite was aligned with the helper's actual fail-closed
message. The helper retains a final newline.

The corrected branch head
`c4b5dff5a1f574a8d92a4687606335293bafe5c7` passed both PR-event workflows:
- Standard CI:
  [53259255224](https://github.com/HelaFaye/mi50-arm/actions/runs/53259255224)
  — all four jobs passed, including ShellCheck, the host RADV mock suite,
  the WIP integration contract, ARM64 QEMU discovery/KFD ABI, the Linux
  v6.18 AMDGPU TTM translation-unit build, and the Resolute ARM64 customizer.
- gfx906 compile checks:
  [53259255293](https://github.com/HelaFaye/mi50-arm/actions/runs/53259255293)
  — x86_64 and aarch64 libdrm builds and gfx906 HSACO/bitsandbytes HIP
  compilation passed. The optional full self-hosted MI50
  ROCm/PyTorch/bitsandbytes job was skipped because no self-hosted MI50 runner
  is configured.

The matching push-event runs also passed:
[standard CI 53259250907](https://github.com/HelaFaye/mi50-arm/actions/runs/53259250907)
and [gfx906 compile checks 53259250830](https://github.com/HelaFaye/mi50-arm/actions/runs/53259250830).

These are CI/compile/mock results only. The laptop's actual Ryzen 7 7730U
RADV inventory and GPU-backed llama.cpp parity have not yet been run; no
physical Orange Pi 5 Plus + MI50 qualification is implied.

PR #31 remains a separate draft WIP. Its head
`b2f279b470ae6acc9460d61d0dc32bb392d01f1f` is still 140 commits ahead and
25 behind current `main`, with merge base
`d726bbe0bb03b419bb91cdadd6ecf048d5cb8758`. Do not transfer or merge the
RADV changes onto that branch until its reviewed catch-up to current `main`
is complete. Re-run the exact-head CI after that future reconciliation.
