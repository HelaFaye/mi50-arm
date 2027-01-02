# Shared local builder contract

Status: implementation in progress on the diagnostic branch. This document defines the shared build-host boundary for MI50 bring-up, Carbide and VexRock. It does not authorize cross-repository pin updates or product image builds by itself.

## Ownership

- mi50-arm owns the RK3588/MI50 platform: Linux kernel, AMDGPU/KFD, PCIe/coherency handling, board firmware integration, reusable Armbian platform work, ROCm/HIP and common diagnostics.
- Carbide owns its hardened server distribution, Proxmox VE integration, deployment policy and its separately pinned OmniCortex workbench integration.
- VexRock owns the gaming distribution: desktop composition, FEX/Wine/Proton, graphics translation, controller/input integration, launchers and game-specific policy.
- The common build host is infrastructure, not a fourth distribution. It must not blur source ownership, product dependencies or release qualification.

## What may be shared

1. Armbian Git objects and source/package download caches, provided the Armbian framework commit and source URL are verified.
2. Docker/containerd image layers and snapshots in one explicitly selected external containerd root. A path is accepted only after inspecting the containerd process selected by dockerd and matching its canonical root.
3. Immutable platform artifacts (kernel, U-Boot/rkbin, firmware, ROCm/HIP prefix) only when complete source pins, patches, configuration, architecture/ABI and SHA-256 evidence match.
4. Host-independent tools and CI evidence keyed to exact immutable source SHAs.

## What remains isolated

- Developer Git checkouts and detached product gitlink worktrees.
- Mutable Armbian customization worktrees when board profile, downstream hooks, patch staging or build outputs differ.
- Per-product run directories, stage attestations, build logs, SBOMs, image outputs, manifests, checksums, and qualification reports.
- Carbide/OmniCortex and VexRock/FEX payloads. They are downstream artifacts, not MI50 platform inputs.

Do not assume two artifacts are reusable merely because they were built from the same Armbian release or kernel version. Their exact inputs and content hashes must match. Free hosted CI currently supplies validation evidence for this headless build, not reusable kernel/bootchain/image binaries.

## Canonical volume layout

The intended root is the operator's existing external volume, with one shared builder root:

    $VOL/
      mi50-arm/                 # ordinary developer checkout; never switched by builder
      mi50-arm-bringup/         # evidence/inspection checkout; preserve untracked reports
      Carbide/                  # independent product checkout
      VexRock/                  # independent product checkout
      mi50-builder/
        source/                 # exact detached MI50 source snapshots
        ArmbianOPi5P/            # Armbian checkouts, cache and pinned source worktrees
        platform-artifacts/      # content-addressed audited platform artifacts
        mi50-bringup-runs/       # MI50 stage logs, audits and attestations
        mi50-bringup-ci-evidence/
        artifacts/carbide-omnicortex/
        artifacts/vexrock-fex/
        products/{mi50-bringup,carbide,vexrock}/
        reports/{mi50-bringup,carbide,vexrock}/
        containerd-root/         # active only when host profile selects it

This is a target layout, not an instruction to move existing directories now. Current historical runs and the 45 GiB Armbian area remain in place. Any later migration must be manifest-driven, hash-checked and reversible.

## Containerd profile and capacity accounting

The current host inspection found Docker's data root at /var/lib/docker and containerd at the default /var/lib/containerd, both on the encrypted system filesystem. The external containerd store is not active merely because a directory exists.

Use the existing host docker-armbian profile switcher to activate the external store, then independently inspect the daemon selected by dockerd. The MI50 builder's scripts/inspect-containerd-root.py performs this process/socket matching and reads the effective configuration when no --root argument is present. MI50_CONTAINERD_ROOT must equal the canonical active root. To restore normal Docker storage after builds, use docker-normal; neither build scripts nor docs should make the profile permanent through fstab or boot-time changes.

For image builds using an external containerd snapshotter, account for:

- 50 GiB free on the active containerd image/snapshot filesystem (10 GiB for patch-only operations).
- 10 GiB free on a distinct Docker data-root for metadata/volumes.
- The stage-specific builder filesystem minimum independently.

Do not count the same filesystem twice, confuse DockerRootDir with containerd's root, or bypass a failing check.

## Reuse modes and current headless bring-up

The headless local runner keeps 120 GiB free for a fresh Armbian worktree. It supports an explicitly selected existing worktree via MI50_ARMBIAN_BUILD_ROOT; this mode requires exact Armbian origin and framework SHA, a clean tracked tree, populated real cache, a real output directory, and an unmounted .tmp path. Only after these checks does the runner use its 80 GiB reuse threshold. Individual kernel/image stages continue checking 50 GiB, boot-chain/firmware stages 20 GiB, and audits must prove current patches compiled. Existing outputs and old stage attestations are not automatically treated as valid evidence.

This first reuse gate is specific to the headless bring-up path. It is not a blanket override for the KDE/ROCm all build or for Carbide/VexRock product builds. The desktop image builder and downstream wrappers retain their own exact source/prefix checks and capacity gates until they consume a reviewed common orchestration API.

## Concurrency and locking

The headless runner currently uses a MI50-specific builder lock. The shared host must serialize any operations that mutate the same Armbian worktree, active containerd daemon profile or shared build root. Do not run MI50, Carbide and VexRock builds concurrently against a shared mutable worktree. A future common lock should be acquired before switching Docker profiles or mutating Armbian state and should use an owner PID, host identity, run ID and a safe stale-lock recovery procedure. No process may delete a lock merely because it appears old.

## Bring-up and qualification sequence

1. Run exact-head free-CI gates for the selected MI50 diagnostic commit.
2. Verify the existing Armbian cache against the committed Armbian source pin and run the no-build preflight.
3. Activate and verify the external containerd profile; rerun preflight with its canonical root supplied.
4. Build and audit kernel, bootchain, firmware and the headless image into a new unique run directory. Preserve all prior outputs.
5. Boot the image on the Orange Pi and collect the read-only PCI/BAR/VBIOS/BAR5 evidence baseline.
6. Diagnose the SR-IOV VF-detection/MCBP/mailbox path and PCI resource allocation before any authorized configuration experiment.
7. Only after MI50 platform qualification, update Carbide and VexRock's immutable MI50 gitlinks in separate changes, each with exact-head tests and its own product preflight.
8. Build Carbide and VexRock as separate images from the validated common platform artifacts; keep product overlays and qualification reports independent.

## Evidence labels

A clean source preflight, CI success, cached download, component package build, image audit, QEMU boot, physical PCI enumeration, AMDGPU initialization, KFD/HIP execution, Vulkan workload and gaming application test are distinct evidence gates. Do not promote one result into a claim about a later gate.
