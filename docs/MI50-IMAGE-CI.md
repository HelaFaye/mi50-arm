## QEMU image-boot workflow selection

The RK3588 QEMU image-boot workflow was changed on PR #23 head `fcf9d6cf0748045ed4cc20c892e9e817cb31af58` (PR harness run [#51037675866](https://github.com/HelaFaye/mi50-arm/actions/runs/51037675866) passed) and has two distinct paths. Pull requests that
touch the harness run only shell/Python lint and static release-selection
contract tests; they do not boot an arbitrary previously published image.
An actual QEMU boot is manual-only and requires the operator to supply both
the immutable MI50 alpha release tag and the exact 40-character source commit.
The harness checks that the tag's 12-character commit prefix matches the
supplied SHA, resolves that tag through the GitHub Releases API, and verifies
the release target and image manifest before downloading and booting its
assets. A serial login marker is emulation evidence only; it is not physical
Orange Pi 5 Plus/MI50 qualification or a display-path pass.

---

# MI50 Resolute image CI

Ordinary GitHub Actions CI runs on pushes and pull requests. The expensive
full-image build is intentionally **not** triggered automatically by pushes:
the preferred path is the one-shot local script below. The separate
`MI50 Resolute image rebuild` workflow is manual-only and is available when a
dedicated self-hosted image-builder runner has been configured.

The raw image is approximately 15.59 GiB, and a complete build needs at least
24 GiB RAM plus 120 GiB free persistent storage on the builder filesystem.
An image-only rebuild that reuses an existing validated ROCm prefix requires
50 GiB free. Armbian's official requirements allow native Armbian/Debian 13
(Trixie) builds or containerized builds on any Docker-capable Linux host.
This project uses the containerized path, so Arch Linux is an acceptable host
when Docker Engine is available. See the
[official Armbian build requirements](https://docs.armbian.com/build-framework/getting-started/)
and [Docker build instructions](https://docs.armbian.com/build-framework/building-with-docker/).

## Headless MI50 bring-up: one-shot local build

The headless diagnostic image is separate from the KDE desktop image and
intentionally excludes ROCm userspace. The part that cannot be completed by
the free GitHub-hosted CI runners is the actual Armbian artifact/image build:
the pinned ARM64 kernel package, RK3588 U-Boot/rkbin boot chain, firmware
packages, final headless Resolute image, and their audits.

The former **MI50 headless bring-up image** Actions workflow was retired from
this branch. It required a repository self-hosted runner that was not
configured, so run [#3](https://github.com/HelaFaye/mi50-arm/actions/runs/52102294078)
remained queued after its validation job. No kernel/component build began and
no image was produced. Do not register a runner or dispatch that retired
workflow again.

Use `scripts/run-mi50-headless-bringup-local.sh` for the remaining build. It
does not require GitHub-hosted runner upgrades, a self-hosted runner, a third
party Actions app, `gh`, or paid compute. The script:

1. Resolves the selected Git branch (default `main`) to an exact commit SHA,
   then fetches a clean detached source snapshot into
   `$MI50_BUILDER_ROOT/source/mi50-arm-<commit>`. It does not modify the
   checkout from which the script was launched.
2. Reads the immutable source pins from
   `armbian/config/mi50-bringup-source-pins.env` in that snapshot and checks
   each repository commit/ref relationship before any Armbian build begins.
3. Requires the standard `ci.yml` run for that exact commit and verifies
   these jobs are completed successfully: `checks`, ARM64 QEMU discovery/KFD,
   ARM64 AMDGPU TTM object compilation, and the native ARM64 Resolute
   customizer. Their run and job IDs are written to `ci-evidence.json`.
4. Runs the audited kernel, boot-chain, firmware, and final-image
   build helpers sequentially on the same local host. Each component produces
   its own log, audit report, package hashes and SHA-256-bound attestation;
   later stages reject missing, failed, stale or mismatched evidence.

For kernel, boot-chain and firmware stages, the builder passes
`ARTIFACT_IGNORE_CACHE=yes`. Armbian otherwise accepts local/revisioned or
remote OCI package caches; a cache hit or re-versioned package is not evidence
that the pinned inputs were built during this run. Cache bypass does not purge
source trees, Git object databases or compiler-object caches. Each component
audit requires its package to be newer than that stage's
`build-start.marker`. The boot-chain audit binds `BOOTSOURCEDIR`, the actual
U-Boot compile path and the selected worktree's exact Git HEAD before
inspecting the packaged RK3588 DDR and BL31 inputs. The firmware audit binds
the pinned Armbian firmware archive and Linux firmware install operations, or
requires complete immutable OCI-manifest provenance when a verified remote
cache path is explicitly used.
5. Uses at least six Armbian build threads by default for component and image
   stages. Set `MI50_BUILD_THREADS` to a higher integer when the host has that
   many online logical CPUs; values below six or above the available CPU count
   are rejected. The original retained kernel stage was built with four
   threads and is not rebuilt just to change this setting.
6. Adds the exact-commit free-CI evidence and its SHA-256 to the final image
   manifest. Raw image, compressed image, checksums, manifest, evidence,
   component attestations and logs remain in the local builder root.

### Reusing an existing Armbian checkout without weakening the build gate

The headless runner keeps the default **120 GiB** free-space requirement for a
fresh Armbian worktree. It has a narrower cache-reuse mode when
MI50_ARMBIAN_BUILD_ROOT explicitly names an existing directory under
$MI50_BUILDER_ROOT/ArmbianOPi5P/build-mi50-bringup-*. Before accepting the
lower **80 GiB** builder-space threshold, the launcher verifies that the path
is not a symlink; its Git origin is exactly
https://github.com/armbian/build.git; its HEAD equals the exact pinned
MI50_ARMBIAN_FRAMEWORK_COMMIT; its tracked files are clean; its cache directory
is real and non-empty; its output directory exists; and its Armbian .tmp path
is not already mounted. The selected path is exported to every component and
image stage so they cannot silently create a second Armbian worktree.

The 80 GiB threshold is a bounded reuse mode, not an unconditional bypass:
kernel and final-image stages still recheck their own 50 GiB minimum, and
boot-chain/firmware stages recheck 20 GiB. The kernel audit must still prove
that the current diagnostic patch was applied and required objects compiled;
old output files and old attestations are not accepted as evidence for the new
run. If a reuse check fails, use the fresh-build path only after providing its
120 GiB free-space requirement. Do not delete or prune old caches to make
preflight pass.

When MI50_CONTAINERD_ROOT is supplied, the storage helper now runs
scripts/inspect-containerd-root.py against the live process table and requires
the inspected containerd daemon selected by dockerd to use exactly that
canonical root. A directory on the external volume is not proof that Docker
is using it. Capacity is then checked separately: at least 50 GiB on the
active containerd image/snapshot filesystem and 10 GiB on a distinct Docker
data-root. On the inspected EndeavourOS host, Docker still uses the default
containerd root on the encrypted system filesystem. Activate the existing
docker-armbian profile and verify its active root before setting
MI50_CONTAINERD_ROOT.

### What is reused from free CI

The standard CI workflow is the source of reusable *validation results*,
not prebuilt image components. The workflow currently uploads no reusable
kernel, boot-chain, firmware or image binaries. The ARM64 `amdgpu_ttm.o`
object is a compile check against the pinned Linux source; it is not a
substitute for the Armbian-configured kernel package and is not injected into
the image. The local Armbian build still creates and audits the actual package.

The gfx906 compile workflow is deliberately not a prerequisite here because
the headless image includes no ROCm userspace payload. Its HSACO and
bitsandbytes compile results apply to the separate ROCm development path, not
to this diagnostic image.

### First-boot PCIe, BAR and VBIOS evidence bundle

The diagnostic branch makes first-boot evidence collection part of the image
rather than requiring interactive commands on the Orange Pi 5 Plus.

During the kernel component stage, `prepare-mi50-bringup-image.sh` stages both
`0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch` and
`0002-amdgpu-log-vega20-sriov-detection.patch` into
`userpatches/kernel/archive/rockchip64-6.18`. Armbian's
`kernel_post_patching` extension hook verifies the GTT, VF/IOV and MCBP
diagnostic source markers, then refreshes the modification times of
`amdgpu_ttm.c`, `amdgpu_virt.c` and `amdgpu_device.c`. This invalidates
only the three patched translation units in Kbuild's incremental object
cache; it does not delete source, object or package caches. The kernel audit
requires fresh compile markers for TTM and both Vega20 objects.

The audit checks both patch hashes and the GTT source implementation. For the
Vega20 diagnostics it verifies the final patched source still contains the
PCI_COMMAND read, raw VF/IOV register state, BAR0/BAR2/BAR5 resource windows,
and MCBP decision markers. It does not require the original diagnostic diff to
reverse cleanly after Armbian's subsequent kernel patch series have modified
surrounding context. The command log must record the diagnostic patch and
compilation of `amdgpu_virt.o` and `amdgpu_device.o`; additionally, each
object file's modification time must postdate its corresponding patched
source. Missing log or freshness evidence fails the kernel-stage audit.

The target rootfs installs `mi50-bringup-pci.py` beside the collector. On
first boot, `mi50-bringup-collect.service` writes a protected report directory
under `/var/log/mi50-bringup/<run-id>/` and updates the `latest` symlink. Its
baseline contains:

- `04-pci-inventory.txt`, `05-pcie-tree.txt`, `06-dmesg.txt` and the kernel
  journal, captured before GPU userspace probes;
- `16-pci-vbios.json`, including PCI_COMMAND, BAR0/BAR2/BAR5 start/end/flags,
  `resource0_resize`/`resource2_resize`, `vbios_version`, PCI ROM sysfs
  presence metadata, and the exact Vega20 register derivation;
- any available cached `/sys/kernel/debug/dri/*/amdgpu_vbios` ROM, saved as a
  read-only report artifact with size, SHA-256 and PCIR/board-part metadata;
- the raw kernel `SR-IOV diagnostic` and `MCBP diagnostic` lines parsed from
  this boot's dmesg, plus the full original log.

Linux encodes the ReBAR capability mask with bit 0 = 1 MiB, so bit 8 denotes
256 MiB. The `resource0_resize` write selector for 256 MiB is the numeric
value `8`; that selector is not the capability-mask bit. The helper decodes
this distinction and does not write it.

If debugfs is not mounted, the collector attempts to mount it read-only and
records the result/read-only state. An existing mount is left untouched; no
read/write mount fallback is attempted. The cached `amdgpu_vbios` file is only
opened for reading.

The collector publishes and fsyncs the PCI/kernel/VBIOS baseline before
running `check-mi50.sh`, `vulkaninfo`, `rocminfo`, or the optional userspace
BAR5 probe. The final probe is an isolated child process that reads only
BAR5 byte offset `0x3794`, derived from
`NBIO_BASE__INST0_SEG2 0x0D20 + mmRCC_IOV_FUNC_IDENTIFIER 0x00C5 = 0x0DE5`.
A timeout or child signal is recorded; it is not retried.

The collection path is read-only: it does not enable/read the PCI ROM sysfs
attribute, resize BARs, write PCI config, or flash a VBIOS. Debugfs ROM
collection is limited to the driver's already-cached read-only
`amdgpu_vbios` blob and a 2 MiB safety limit. Linux's `debugfs_create_blob()`
path may leave the inode size at zero even though the blob can be read, so the
helper determines its size from a bounded content read of at most 2 MiB + 1
byte rather than trusting `stat().st_size`. A physical board boot is still
required to establish whether this path completes safely and whether the
kernel register read and userspace BAR5 read agree.

### Firmware artifact provenance: source build vs remote OCI cache

Armbian's `firmware-full` target may obtain its Debian package from the pinned
GHCR OCI artifact cache. A cache hit is a completed artifact retrieval, not a
claim that the local run compiled the two firmware source repositories. The
firmware audit therefore uses two separate provenance paths:

- A source-build path still requires both exact local Git source checkouts and
  the retained archive/install evidence.
- A remote-cache path is accepted only when the raw Armbian `command.log`
  records the exact ORAS artifact reference, cache hit and retrieval, both
  full firmware source revisions, the framework packaging-script hash, and
  the OCI manifest digest. The source-ref-derived artifact tag must agree with
  the Debian package's `Armbian-Original-Hash` control field.

Both paths unpack the package and hash its Vega 20 firmware payload. The raw
`command.log` is retained unchanged and its SHA-256 is bound into the firmware
audit, attestation and stage gate. A partial source-checkout state is rejected;
the auditor will not combine incomplete Git evidence with cache metadata.

### Run the local build

The bootstrap script can be downloaded without cloning the repository
manually; it fetches the exact current source branch itself:

```bash
curl -fsSLo run-mi50-headless-bringup-local.sh \
  https://raw.githubusercontent.com/HelaFaye/mi50-arm/main/scripts/run-mi50-headless-bringup-local.sh

MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  bash ./run-mi50-headless-bringup-local.sh --check-only

MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  bash ./run-mi50-headless-bringup-local.sh
```

### Resume a preserved kernel build

Use `--resume` when a kernel stage already exists and has passed its recovered
audit. This mode still requires successful exact-head standard CI before it
starts any new Armbian build. It verifies the old run ID, source identity,
machine fingerprint, kernel audit, build log and artifact hashes; it refuses
to overwrite an existing boot-chain, firmware or image stage.

The preparation helper migrates only exact, hash-pinned prior MI50 family
configuration revisions. This includes the file recorded by the original
four-thread kernel builder commit `8081d83bccc947a0bece035b031ba8da0fc3ae9c`
(SHA-256 `8ace0a06c74627596fc8cfffc5826770ea2412e3eee7f7da75297f7989a1f4c7`).
It atomically replaces that exact known revision with the current committed
family configuration. Unrecognized local modifications remain rejected; do
not manually overwrite the staged file to bypass this check.

For the December 27, 2026 retained kernel run, its original platform/build
identity is `cc82aff216c9cce86785b89d571647857ef26104`, run ID
`local-20261227T195950Z-1619137`, attempt `1`, and pinned Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a`. The kernel used four threads.
First pull the current exact branch snapshot. This preflight will stop before
any build while standard CI is queued, but it leaves the immutable source
snapshot available for the recovery audit:

```bash
export MI50_SOURCE_REF=feat/local-headless-bringup
bash ./run-mi50-headless-bringup-local.sh --check-only
```

Then generate a fresh report and recovered attestation without rebuilding the
kernel:

```bash
PLATFORM_COMMIT=cc82aff216c9cce86785b89d571647857ef26104
ARMBIAN_COMMIT=3342199060c4d79079e2bca39b31ef089697429a
RUN_ID=local-20261227T195950Z-1619137
RUN_DIR="$MI50_BUILDER_ROOT/mi50-bringup-runs/$RUN_ID-1-$PLATFORM_COMMIT"
ARMBIAN_BUILD="$MI50_BUILDER_ROOT/ArmbianOPi5P/build-mi50-bringup-$PLATFORM_COMMIT-$ARMBIAN_COMMIT"
RUNNER_SHA=$(git ls-remote https://github.com/HelaFaye/mi50-arm.git refs/heads/feat/local-headless-bringup | awk '{print $1}')
SOURCE_REPO="$MI50_BUILDER_ROOT/source/mi50-arm-$RUNNER_SHA"

python3 "$SOURCE_REPO/scripts/audit-mi50-bringup-component.py" \
  --stage kernel --repo-root "$SOURCE_REPO" --build-root "$ARMBIAN_BUILD" \
  --build-log "$RUN_DIR/kernel/armbian-build.log" \
  --command-log "$RUN_DIR/kernel/command.log" \
  --report "$RUN_DIR/kernel/audit-recovered-v4.json" \
  --repo-commit "$PLATFORM_COMMIT" --builder-commit "$PLATFORM_COMMIT" \
  --run-id "$RUN_ID" --build-threads 4

python3 "$SOURCE_REPO/scripts/attest-mi50-bringup-component.py" \
  --stage-dir "$RUN_DIR/kernel" --audit-report audit-recovered-v4.json \
  --build-log armbian-build.log --repo-commit "$PLATFORM_COMMIT" \
  --builder-commit "$PLATFORM_COMMIT" --armbian-commit "$ARMBIAN_COMMIT" \
  --run-id "$RUN_ID" --run-attempt 1 \
  --runner-name "local-$(hostname -s)" --build-threads 4

python3 "$SOURCE_REPO/scripts/verify-mi50-bringup-stage-gates.py" \
  --run-dir "$RUN_DIR" --stages kernel --repo-commit "$PLATFORM_COMMIT" \
  --armbian-commit "$ARMBIAN_COMMIT" --run-id "$RUN_ID" \
  --run-attempt 1 --runner-name "local-$(hostname -s)"
```

Once the current branch's four required CI jobs pass, resume with:

```bash
export MI50_SOURCE_REF=feat/local-headless-bringup
export MI50_BUILD_SOURCE_COMMIT="$PLATFORM_COMMIT"
export MI50_RESUME_RUN_DIR="$RUN_DIR"
export MI50_RESUME_RUN_ID="$RUN_ID"
export MI50_RESUME_RUN_ATTEMPT=1
export MI50_ARMBIAN_BUILD_ROOT="$ARMBIAN_BUILD"
export MI50_BUILD_THREADS=6

bash ./run-mi50-headless-bringup-local.sh --resume --check-only
bash ./run-mi50-headless-bringup-local.sh --resume
```

The first command is a preflight only. The second reuses the attested kernel and
runs the U-Boot/rkbin, firmware and image stages with six or more threads. Keep
the existing run directory and Armbian checkout intact.

Set `MI50_SOURCE_REF` to another pushed branch when needed; it defaults to
`main`. Build helpers default to six threads; `MI50_BUILD_THREADS` may raise
that count but cannot lower it or exceed the host's online logical CPUs.
`MI50_ARMBIAN_BUILD_ROOT` can point to an existing
`ArmbianOPi5P/build-mi50-bringup-*` checkout inside the builder's
`ArmbianOPi5P` directory to resume component work without duplicating the
pinned Armbian checkout. When resuming a run created by an older MI50 source
revision, set `MI50_BUILD_SOURCE_COMMIT` to that run's original 40-character
MI50 source SHA; the newer runner and auditor revisions are recorded separately
as `builder_commit`. For a new run, leave this unset so it defaults to the
current source snapshot. Set `GH_TOKEN` or `GITHUB_TOKEN` only if the public
GitHub API rate limit requires authentication. No GitHub CLI is used and no
token is written to the repository.

### Local build host requirements

- Linux x86-64 with at least 24 GiB RAM.
- At least 120 GiB free on the selected persistent builder filesystem.
- Docker Engine with at least 50 GiB free on its image/snapshot store when it
  is separate from the builder filesystem. If the containerd image store has
  a separate root, set `MI50_CONTAINERD_ROOT`; the storage helper separately
  checks its free space and Docker's metadata root.
- Git, curl, Python 3, Zstandard, ext4/loop/mount utilities and the other
  commands checked by the script. Docker must work for the invoking user.
- Sudo access for loop-device attachment and mounting the isolated Armbian
  `.tmp` scratch filesystem. The script requests authorization once and
  refreshes its sudo timestamp during the long build; it does not install host
  packages, change boot settings, repartition disks, or change global mount
  flags.

Arch Linux is supported because the pinned Armbian build runs inside its
Debian Trixie Docker environment. The script has a `--check-only` mode; it
pulls the source snapshot and verifies CI/resource prerequisites but does not
download Armbian source trees or start component/image builds.

The build is local-only: no release, public artifact upload, or external image
transfer is performed. Physical Orange Pi
5 Plus boot and MI50 PCIe/AMDGPU/KFD/HIP testing remain separate qualification
gates. The image manifest must continue to say `hardware_validation: not_tested`
until the exact image SHA is tested on the physical target.

## Full KDE/ROCm image: preferred local build path

A permanent GitHub self-hosted runner is **not required**. The preferred path
for the first image is a one-shot build on a maintainer's own x86-64 Linux
workstation with at least 24 GiB RAM, Docker Engine, and 120 GiB free
persistent storage for the builder workspace.

From a clean, committed checkout at the intended source revision, first run
the non-destructive preflight. A named branch and a detached Carbide
submodule checkout are both supported; the exact source commit SHA is recorded:

```bash
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  ./scripts/run-mi50-resolute-image-local.sh all --check-only
```

When preflight passes, start the complete build:

```bash
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  ./scripts/run-mi50-resolute-image-local.sh all
```

The `--check-only` mode verifies the host and both build stages. It may
create the selected builder-root directory if it does not exist, but it does
not download source trees, prepare Armbian work trees, or start compilation.

The build directory defaults to `$HOME/mi50-builder` when
`MI50_BUILDER_ROOT` is omitted. The `all` mode requires 120 GiB free at
startup; `image` mode requires 50 GiB free when reusing a completed ROCm
prefix. The script checks RAM, disk space, architecture, the cross-build
toolchain, Docker CLI/daemon access, Docker's data-root, loop-mount
permissions, and gfx906/AArch64 compiler targets before starting an expensive
build. If Docker's data-root is on a different filesystem from the builder
workspace, the default Docker storage check requires at least 50 GiB free
there. For Docker's containerd image store on a separate filesystem, set
`MI50_CONTAINERD_ROOT` to the active containerd root: preflight requires
50 GiB free there and 10 GiB on a distinct Docker data-root for metadata and
volumes. If either storage root shares the builder filesystem, the builder
capacity check accounts for it. The containerd root is normally `root:root`
mode `0700`, so preflight checks and resolves it with `sudo -n`; refresh sudo
with `sudo -v` first. The Carbide local launcher verifies the
containerd root selected by dockerd before exporting this variable. The
builder refuses a dirty checkout so the artifact's source commit is unambiguous.

Armbian is invoked with `PREFER_DOCKER=yes`, its supported containerized
build path. The pinned Armbian framework uses its Debian Trixie build
environment, so the host does not need Armbian's Debian-specific host
packages. Armbian's Docker launcher creates a build container and named cache
volumes. With Docker's containerd image store enabled, image layers and
snapshots live under containerd's configured root, while Docker's data-root
continues to hold daemon metadata and volumes. The host must allow
the current user to run `docker info` and use the Docker daemon (normally via
the `docker` group). The launcher also checks non-interactive sudo access
for the host-side image audit and loop-device operations (`losetup`,
`mount`, and `umount`). Run `sudo -v` before the build to refresh your
authentication ticket. Do not configure blanket passwordless sudo.

The pinned Armbian Docker launcher normally maps `.tmp` from an anonymous
Docker volume. On hosts where Docker's data-root inherits restrictive
`nodev` or `noexec` flags from an external filesystem, that volume fails
Armbian's temporary-directory safety check. The MI50 builder applies a small,
version-checked, context-anchored patch to the isolated Armbian checkout so
Linux bind-mounts `.tmp` from a dedicated host workspace mounted with
`dev,exec,nosuid`. The patch applies with ordinary `git apply` (without the
zero-context override) and is regression-tested against an excerpt from the
exact pinned Armbian framework commit. The external filesystem and Docker
data-root retain their original mount flags.
The workspace is unmounted after the Armbian stage. Interactive local
builds refresh sudo before image assembly and keep the sudo timestamp
alive through long Docker/kernel/rootfs operations; noninteractive
runners remain fail-closed. If unmount fails, the Armbian `.tmp`
compatibility patch remains applied while the mount is active, so cleanup
can be retried safely rather than reversing a live mount.

Armbian creates the whole image file in `.tmp`. The Resolute KDE profile's
image is about 16 GiB (the first local build measured a 9,777 MiB rootfs and a
15,988 MiB image). A 4 GiB tmpfs filled up there, and the image's ext4 went
read-only mid-copy. So the default backing (`MI50_ARMBIAN_TMP_BACKING=disk`)
works like this:
- a fresh sparse ext4 file, `$MI50_BUILDER_ROOT/ArmbianOPi5P/armbian-tmp.ext4`,
  sized by `MI50_ARMBIAN_TMP_DISK_SIZE` (default 48G);
- it is loop-mounted with `dev,exec,nosuid` and mode `1777`;
- it is deleted after unmounting.

It uses only the space Armbian writes, on the builder filesystem.
`MI50_ARMBIAN_TMP_BACKING=tmpfs` opts back into a RAM tmpfs, sized by
`MI50_ARMBIAN_TMPFS_SIZE` (default 4 GiB). Use that override only when the
selected operation fits the available RAM; the full image stage needs the
disk-backed default.
The workspace is unmounted and the Armbian source patch is reversed after the
compile, including on normal failure cleanup.

## MI50 APT package repository integration

The intended package channel for Armbian systems is a first-party signed MI50
APT archive that serves validated Debian and Ubuntu suites. The archive is
independent of image publication: each package must pass its component audit,
source-provenance checks, package metadata/dependency review, license/SBOM
checks and package-specific install/upgrade tests before publication. The
complete plan is in
[MI50 platform package release plan](MI50-PACKAGE-RELEASE-PLAN.md).

### Armbian extension hook and timing

The pinned Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a` implements
`custom_apt_repo` in
`lib/functions/rootfs/distro-specific.sh`. The framework invokes the hook
after preparing the Debian/Ubuntu and Armbian sources and sets
`CUSTOM_REPO_WHEN` to `rootfs`, `image-early` or `image-late`.
Its own hook contract warns extensions not to add repositories containing
packages produced by `armbian/build` during `rootfs`; it also recommends
avoiding potentially conflicting sources during `image-early`. The
`image-late` invocation occurs after the final package installation/upgrade
phase.

The MI50 integration is planned to follow that contract:

- Continue installing the exact local, audited Armbian-built kernel and
  firmware packages during image assembly. Do not make the build dependent on
  availability of a live MI50 package server.
- Do not enable the MI50 binary archive at `rootfs` or `image-early`.
  Publish its keyring and source definition only at `image-late`, for
  subsequent updates on the installed board.
- Keep official Debian/Ubuntu and Armbian repositories intact. Use a
  dedicated `Signed-By` keyring, explicit supported suite and ARM64
  architecture, and fail closed for unknown combinations.
- Make repository injection opt-in until the public URL, signing-key
  fingerprint and supported suite matrix are provisioned.

The current `armbian/extensions/mi50-amdgpu.sh` does **not** implement
`custom_apt_repo` yet. Only the pinned framework hook has been verified;
there is no active MI50 APT source, keyring or public archive. Image builds
continue to use their locally staged package artifacts.

A Launchpad PPA may later host Ubuntu source packages that Launchpad can
rebuild for a validated series/architecture. It does not replace the
first-party APT archive for Debian-based Armbian and is not a binary upload
route for prebuilt Armbian packages.

## Optional downstream distribution layer

The core image builder accepts one optional, pinned downstream customization
hook. This is the supported boundary for a distribution such as VexRock:
`mi50-arm` continues to own the kernel, AMDGPU/KFD, PCIe coherency, firmware,
and ROCm/HIP platform base; the downstream hook may add user-space packages,
desktop/game configuration, launchers, controller rules, and other
distribution-owned files.

The six downstream identity/customizer variables are all-or-none. An optional, separate three-value payload group may be supplied when a downstream image needs to stage a prebuilt asset such as a locally built runtime. The payload is generic: the core validates its absolute path, safe filename and SHA-256, copies it byte-checked into `/tmp/overlay`, and records only its name and digest in the image manifest. The downstream customizer remains responsible for validating and installing/extracting the asset. A payload cannot be supplied without a validated downstream identity/customizer.

When the six identity/customizer variables are all unset, the output remains
a core-only MI50 platform image. To include a downstream layer, provide:

| Variable | Required value |
| --- | --- |
| `MI50_DOWNSTREAM_ID` | Short lowercase ID, such as `vexrock` |
| `MI50_DOWNSTREAM_ROOT` | Root of the downstream Git checkout |
| `MI50_DOWNSTREAM_REPOSITORY` | Exact HTTPS GitHub URL expected as its `origin` |
| `MI50_DOWNSTREAM_COMMIT` | Full 40-character commit SHA at `HEAD` |
| `MI50_DOWNSTREAM_HOOK_PATH` | Tracked relative path to a Bash image customizer |
| `MI50_DOWNSTREAM_HOOK_SHA256` | SHA-256 of that hook file |

The optional prebuilt payload group may also be provided:

| Variable | Required value |
| --- | --- |
| `MI50_DOWNSTREAM_PAYLOAD_PATH` | Absolute path to a regular, non-symlink artifact file |
| `MI50_DOWNSTREAM_PAYLOAD_NAME` | Safe basename used for the overlay entry |
| `MI50_DOWNSTREAM_PAYLOAD_SHA256` | SHA-256 of the exact artifact bytes |

The validator refuses a partial configuration, a dirty or nested checkout, a
wrong origin URL, a commit mismatch, an untracked or symlinked hook, a path
that escapes the checkout, a checksum mismatch, or invalid Bash syntax. The
core stages a byte-checked copy into Armbian's `/tmp/overlay` and invokes it
**after** the MI50 core customizer with Armbian's four arguments:
`RELEASE LINUXFAMILY BOARD BUILD_DESKTOP`. The script executes during
Armbian's rootfs customization phase; it is not installed as a runtime hook
unless the downstream script explicitly installs runtime files.

A core-only rerun refuses to reuse an Armbian worktree that still contains a
downstream customization block or staged downstream hook. A different
downstream source cannot silently replace an existing block. Start with a
fresh isolated Armbian worktree or explicitly review and remove stale staged
downstream files before changing the pin.

Example preflight after the downstream repository has a committed hook:

```bash
VEXROCK=/path/to/VexRock
MI50_DOWNSTREAM_ID=vexrock \
MI50_DOWNSTREAM_ROOT="$VEXROCK" \
MI50_DOWNSTREAM_REPOSITORY=https://github.com/HelaFaye/VexRock.git \
MI50_DOWNSTREAM_COMMIT="$(git -C "$VEXROCK" rev-parse HEAD)" \
MI50_DOWNSTREAM_HOOK_PATH=scripts/vexrock-customize-image.sh \
MI50_DOWNSTREAM_HOOK_SHA256="$(sha256sum "$VEXROCK/scripts/vexrock-customize-image.sh" | awk '{print $1}')" \
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  ./scripts/run-mi50-resolute-image-local.sh image --check-only
```

After preflight passes, rerun the same command without `--check-only` to
assemble the image. The resulting JSON manifest records the downstream ID,
repository, exact commit, hook path, and hook SHA-256. The hardware readiness
score remains unchanged: adding a downstream script does not earn Orange Pi
boot, MI50 PCIe/KFD, HIP, Vulkan, or game-compatibility qualification.

The six-field downstream hook-identity contract is implemented and tested in
`scripts/mi50-downstream-layer.sh` and `tests/test-mi50-downstream-layer.sh`.
VexRock's tracked gaming customizer and production wrapper are implemented on
its integration branch. The optional verified-payload staging API needed to
transport its FEX install archive is under draft mi50-arm PR #24. The current
VexRock core pin does not contain that API; its build wrapper therefore fails
closed before image preparation rather than silently omitting FEX. After PR
#24 is accepted and merged, VexRock must advance its immutable core pin in a
separate tested change. Do not use a no-op hook as evidence of integration.

## Patch-only kernel validation

The `patch` mode reuses the same pinned Armbian checkout, Docker `.tmp`
bind-mount compatibility patch, and dedicated `.tmp` workspace mounted with
`dev,exec,nosuid` (sparse ext4 disk backing by default; `tmpfs` remains an
explicit override). It runs only Armbian's noninteractive
`kernel-patches-to-git` action. Do not use `kernel-patch` here: that is an interactive patch-authoring
command and waits for a maintainer to edit the kernel worktree. The automated
command applies the patch stack and creates local commits only in Armbian's
isolated cached kernel worktree; the runner explicitly clears both optional
remote-push settings.

The runner requires the log to prove that the intended RK3588 family override
and pinned Linux 6.18.70 source were selected, no retired CAN or rk3588-1301/1302
HDMI patch was applied, the remaining CAN patch families were retained, and Armbian reached
its `PATCH_ONLY` stop before compilation. A standard-library Python verifier
strips ANSI sequences and rejects individual patch failures, the failed-patch
summary, nonzero problem counts, or any return to the interactive authoring
loop. This is necessary because Armbian's patch-to-Git mode may report patch
application failures without returning a failing process status.

It does not compile the kernel, rebuild ROCm, assemble an image, or read/write
the ROCm prefix.

Run from the current Carbide checkout after updating its MI50 gitlink and
the separate MI50 source checkout to the same exact commit:

```bash
cd "$VOL/Carbide"
sudo -v
MI50_BUILDER_ROOT="$VOL/mi50-arm/build" \\
  bash image/build-platform-base.sh \\
    --platform-source "$VOL/mi50-arm" patch
```

The operation updates only the dedicated Armbian framework worktrees and
the userpatches family override. It refuses a conflicting existing family
file or tracked Armbian worktree modifications, preserves other
userpatches overrides, and reverses the temporary Armbian `.tmp` source
patch plus tmpfs mount during cleanup.

The Orange Pi 5 Plus current kernel is pinned to Linux 6.18.70 at
`commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07`. The override is installed as
`userpatches/config/sources/families/rockchip-rk3588.conf`: Armbian resolves
the family file from the initial board value `BOARDFAMILY=rockchip-rk3588`
before the core family configuration changes `LINUXFAMILY` to
`rockchip64`. A file named `rockchip64.conf` is therefore not the user
override loaded for this board. Image validation requires the build log to
show the correct userpatches family file being sourced and the exact
`KERNELBRANCH` commit value. The final image manifest records the kernel
source ref and the family override SHA-256. Armbian declares
`ARMBIAN_FIRMWARE_BRANCH` readonly in `do_main_configuration()` before it
sources the userpatch family file, so the exact Armbian firmware commit is
passed as an early `compile.sh` `KEY=value` argument for kernel, boot-chain,
firmware, and final-image commands. Do not redeclare this variable from the
family override; the component audit checks the selected value in Armbian's
CLI log.

### Kernel and framework pin (December 24, 2026)

The framework moved from Armbian `db15c9e` (November 27, 2026) to `3342199`
and the kernel from Linux 6.18.68 to 6.18.70. Armbian still builds
rockchip64 `current` from 6.18. Observed on that pair, outside the image
builder (scratch checkout, `patch --batch -p1 -N` in Armbian's name-sorted
order, as `lib/tools/common/patching_utils.py` invokes it):

- all 221 `rockchip64-6.18` patches plus the MI50 GTT patch applied to 6.18.70
  and to 6.18.69 with no failure;
- on 6.18.71, three Armbian watchdog patches (`general-dw-wdt-4`, `-5`, `-7`)
  fail because 6.18.69–6.18.71 stable backported the same `dw_wdt`
  suspend/reset changes. 6.18.71 stays deferred until Armbian rebases them;
- Armbian removed `general-can-1-skb-…` (already in 6.18.68 and later) and the
  `rk3588-1301` HDMI 2.0 scrambling series. The empty CAN override and the
  `rk3588-1302` MI50 build fix that repaired 1301 are retired. Preparation
  deletes only the exact files an earlier run staged, refuses anything else,
  and refuses an Armbian ref that still ships either retired patch;
- Armbian's new `rk3588-Revert-…-remove-attach-encoder-call` patch adds a
  second `drm_connector_attach_encoder()` call on 6.18.70. That call only sets
  `possible_encoders` again; its `WARN_ON(connector->encoder)` stays false;
- with Armbian's `linux-rockchip64-current.config` plus the MI50 extension
  options, `drivers/watchdog/dw_wdt.o`, `drivers/gpu/drm/rockchip/`,
  `drivers/gpu/drm/amd/amdgpu/` and `drivers/gpu/drm/ttm/` cross-compiled
  (GCC 13.3, `aarch64-linux-gnu`) with no errors or warnings. That covers
  only those directories, not a full kernel or image build;
- the Armbian Docker `.tmp` patch still applies with `--unidiff-zero`, and the
  `custom_kernel_config` and `extension_prepare_config` hooks the MI50
  extension uses are unchanged.

A ROCm prefix built while the framework pin was `db15c9e` stays reusable.
`build-rocm-arm64-cross.sh` builds against its own Ubuntu Noble sysroot and
reads nothing from the Armbian framework, so the manifest's `ARMBIAN_REF` is
a provenance label. `scripts/mi50-prefix-provenance.py` accepts that exact
previous ref (`PRIOR_ARMBIAN_REFS`) only when the prefix's full input digest
still matches, and the image manifest records it as
`rocm_prefix_armbian_ref`, next to `armbian_build_ref_requested`.

ROCm stays on 6.3.3, the last release whose support matrix lists MI50/gfx906
(see `docs/ROCM.md`). Only a full image build and the Orange Pi 5 Plus boot
check verify the result.

The `all` mode builds the ARM64 ROCm/HIP core prefix, including rocBLAS,
hipBLAS and gfx906 Tensile kernels, then assembles and audits the Armbian
image. The six primary ROCm repositories are checked out at immutable commit
SHAs resolved from the ROCm 6.3.3 release tag; the BLAS dependencies are also
commit-pinned. The prefix input fingerprint covers the source-pin script, and
the final image manifest records every ROCm/BLAS source commit. It uses the
same underlying build and verification scripts as GitHub Actions. The build
may take several hours; the LLVM stage is the longest part. Build parallelism
defaults to four jobs and can be changed with `MI50_BUILD_JOBS` and
`MI50_LLVM_JOBS`.

After the image passes its audits, the script validates the alpha readiness
manifest and retains its release assets under the selected builder root. By
default it does **not** publish to GitHub. To publish the completed artifact
as an alpha pre-release, authenticate GitHub CLI, push the exact source
commit, and run:

```bash
gh auth login
MI50_BUILDER_ROOT=/path/to/large-volume/mi50-builder \
  ./scripts/run-mi50-resolute-image-local.sh all --publish
```

Before publication, the builder mounts the finished image read-only,
checks its raw SHA-256 against the manifest, generates an SPDX 2.3 inventory
from the installed dpkg database and immutable ROCm/Armbian/Linux/project
source commits, and retains the exact pinned-source and installed license,
copyright, package and firmware notice files. The report includes the SBOM,
notice archive, checksums and `README-notices.txt`; the local publisher refuses
to publish if any of these assets or checksums are missing.

The `--publish` option checks that the build commit is visible in the target
GitHub repository, then uploads the split image, checksums, manifest, SBOM,
notice archive, download instructions, and Armbian build log as a GitHub
prerelease. SPDX license fields remain `NOASSERTION` where the package/source
metadata does not support a reliable expression; the accompanying notice
archive preserves the underlying texts for review. This is not legal clearance
or a legal opinion. The artifact does not promote beyond ALPHA: beta and release-candidate
promotion require the hardware evidence specified in
[RELEASE-READINESS.md](RELEASE-READINESS.md).

Other modes are available:

- `rocm` builds the ARM64 ROCm/HIP prefix, rocBLAS, hipBLAS and gfx906 Tensile kernels.
- `image` reuses a previously built prefix only when its provenance manifest
  matches the current build inputs, then assembles and audits the image.
- `--no-publish` explicitly keeps the result local.

The local script does not install host dependencies, repartition disks, or
modify system boot configuration. Prepare the builder and Docker storage
before starting. **Arch Linux is supported for this workflow through
Armbian's Docker build path**, which runs the pinned build framework in its
Debian Trixie container rather than on the Arch host. This matches Armbian's
official rule: any Docker-capable Linux host may build containerized, while
native builds are limited to Armbian/Debian 13 (Trixie).

The cross-build accepts either `mmdebstrap` or `debootstrap`, and either
`qemu-aarch64-static` or `qemu-aarch64`; those are prerequisites for the
separate ROCm ARM64 sysroot build on the host. The Armbian Docker container
provides its own host build dependencies and checks ARM64 binfmt/QEMU from
inside the container.

The experimental x86-64-to-AArch64 cross-build also bootstraps the Noble
Mesa/GLVND runtime from the Ernst PPA at the explicitly pinned
`1.7.0+git2611101655.8731041~n~mesarc0` revision. Runtime and GL/EGL
development archives are verified against committed SHA-256 pins, and the
minimal PPA package index is generated from those pins rather than fetched
from the mutable live index. Refreshing this dependency requires reviewing
and updating the complete runtime/development version and hash set together.

ARM64 debootstrap and chroot operations use temporary bind-mounted views
with device-node and execution support when the persistent builder filesystem
is mounted `nodev` or `noexec`. The build script recursively cleans these
temporary views without changing the original builder-volume mount options.

## Legacy manual Actions workflow for the full KDE/ROCm image

`.github/workflows/mi50-resolute-image.yml` is a separate, manual-only
workflow for the full KDE/ROCm desktop image. Its existing jobs still require
the `mi50-image-builder` self-hosted runner and its persistent Armbian cache.
That workflow is not used by the one-shot headless build described above.

The supported no-runner paths are:
- `scripts/run-mi50-headless-bringup-local.sh` for the headless diagnostic image;
- `scripts/run-mi50-resolute-image-local.sh` for the full KDE/ROCm image.

Do not register a runner solely to execute the headless build. The full-image
Actions workflow is retained for compatibility but is not required by either
local build script. Its manual workflow does not change the local-only,
no-publication default.

## Outputs and verification

### Pre-release maturity contract

The canonical, repository-wide policy is
[Release readiness and maturity](RELEASE-READINESS.md). It defines the
quantitative gates, required test evidence, and artifact-promotion rules:

| Tier | Score | Required evidence |
| --- | ---: | --- |
| **Alpha pre-release** | **70/100** | Included source-built components compile (40 points) and every image-integrity audit passes (30 points). Physical board/GPU tests may be untested. |
| **Beta pre-release** | **85/100** | Alpha plus 3/3 successful cold boots of the exact image SHA-256 on an Orange Pi 5 Plus (15 points). |
| **Release-candidate pre-release** | **100/100** | Beta plus 5/5 MI50 PCIe/driver/KFD cold-start checks (7 points) and the HIP workload gate (8 points): 10/10 HIP smoke runs, complete GPU parity, and a 30-minute inference soak. |

Each gate is all-or-nothing. Skipped or missing evidence is `not_tested`;
failed tests are `failed`; neither earns points. Hardware evidence belongs
to the exact raw image SHA-256. A rebuild resets hardware qualification.
Promote by publishing the same image bytes and checksum with new evidence;
do not silently rebuild during promotion.

The first successful downloadable Resolute build is expected to be
**ALPHA (70/100)**. Its manifest, release title, and download notes must state
the tier, score, and hardware limitations. The MI50 platform image includes the ARM64 ROCm/HIP runtime, rocBLAS,
hipBLAS, gfx906 Tensile kernels and MI50 kernel integration. It does not
include PyTorch or bitsandbytes. The image audit checks that the BLAS
libraries and gfx906 Tensile kernels are present in the packaged payload.


The raw image remains on the selected local or self-hosted builder filesystem under:

```text
$MI50_BUILDER_ROOT/ArmbianOPi5P/build-mi50-clean/output/images/
```

The compressed `.img.zst` stream is split into 1800 MiB parts. Each part,
the compressed-image checksum, raw-image checksum, JSON manifest, download
instructions, and Armbian build log are staged under a run-specific directory
on `$MI50_BUILDER_ROOT`. The local script can publish these assets with
`--publish`; local release tags identify the alpha tier, source commit, and
local run. The optional Actions workflow uses a separate run-numbered tag.

GitHub Releases permit up to 1000 assets per release, with each individual
asset smaller than 2 GiB; there is no aggregate release-asset size or bandwidth
limit. Splitting the image below 2 GiB per file avoids the much smaller,
account-wide GitHub Actions artifact-storage quota. The release is a public
prerelease because this repository is public; release assets remain available
until the release is deleted. Each published artifact has a distinct tag so
its source commit and build run remain traceable.

Download every `.part-NNN` asset into one directory, then follow
`README-download.txt` in the release to reassemble the original Zstandard
image and verify its SHA-256 before decompression. The raw image itself remains
on persistent builder storage and is not uploaded. If release publication
fails, the build job fails rather than reporting a downloadable build.

The shared image builder verifies the raw image checksum, GPT/ext4 layout,
Resolute release identity, AArch64 ROCm executables, symlink containment,
MI50 systemd and udev integration, and presence of the built `amdgpu.ko`
module.

It also requires a build log for the exact kernel package installed in the
image (its version, for example `6.18.70-S…-R448a`, hashes the source,
config and patch set). That log must show:
- the pinned Linux 6.18.70 source;
- the MI50 GTT patch;
- no retired rk3588-1301 HDMI series or rk3588-1302 MI50 build fix;
- compilation of `amdgpu_ttm.o`.

Armbian reuses an unchanged kernel package from its cache, and that run's log
then shows no patching or compiling. Armbian also keeps only its latest log.
So the builder copies each kernel-compiling run's log to
`$MI50_BUILDER_ROOT/ArmbianOPi5P/kernel-build-logs/kernel-<version>.log.ans`.
A later run that reuses the package is checked against that copy. If no copy
exists, the build is refused, and the error names the cached package files to
remove so the next build compiles the kernel again. The manifest records the
package version and the log that built it.

For each successful build, the image output directory contains:

- the raw `.img` image;
- a `.img.zst` compressed copy;
- SHA-256 sidecars for both;
- a `.manifest.json` with source revisions and payload/image digests.

The release contains 1800 MiB `.img.zst.part-NNN` segments plus the sidecars,
manifest, download instructions, and build log.

The builder also requires a provenance marker in the cache before a
no-ROCm-rebuild run, so an untracked or mismatched prefix is not reused
silently. New prefixes use `PREFIX_INPUTS_SHA_VERSION=2`: the digest hashes
each source file's SHA-256 together with its repository-relative path, so it
is independent of the checkout location. The original prefix source commit
and verified digest version/hash are retained in the final image manifest.
The original prefix source commit remains recorded as
`rocm_prefix_source_commit`.

A narrowly scoped compatibility path accepts the existing unversioned v1
prefix only when all of the following match: ROCm 6.3.3, the pinned Armbian
framework ref, original MI50 source commit
`bb2bcf53f050b7adf52b3c5dbab5717b949ca95b`, and the exact legacy v1 digest
recomputed from the current build script and its referenced patch files using
the historical absolute path label ending in
`/Carbide/platform/mi50-arm`. That label is supplied only by the Carbide
adapter after it confirms the source checkout matches the immutable MI50
gitlink. Direct MI50 invocations without that adapter context fail closed for
unversioned manifests. Any changed script/patch byte, source commit, Armbian
ref, or ROCm version rejects legacy reuse; the existing prefix and manifest
are not rewritten.

These are build-time and filesystem checks. They do not establish that the
Orange Pi 5 Plus boots successfully or that the MI50 is detected and executes
HIP workloads. Those tests determine promotion from alpha to beta and release
candidate under [RELEASE-READINESS.md](RELEASE-READINESS.md).


## Cache correctness and target-rootfs dependency audit

The builder's `rocm` and `image` modes check separate prerequisite sets.
The ROCm cross-build mode requires the host LLVM/AMDGPU toolchain, QEMU and
`mmdebstrap`; it does not require Zstandard, partition tools, Docker, loop
devices, or mount privileges. Image mode requires Docker Engine access plus
Zstandard, partition tools, loop devices, and host mount privileges for the
read-only image audit. The Armbian image build runs in its Debian Trixie
container with `PREFER_DOCKER=yes`; Debian-specific host dependencies and
ARM64 binfmt/QEMU checks are handled inside that container.

When a `rebuild_rocm=true` job succeeds, it removes the dedicated
`mi50-resolute-stage` copy. The subsequent image job must therefore stage the
newly built `target-rocm` prefix instead of reusing an older
`/opt/rocm` snapshot. Image-only rebuilds remain idempotent and can reuse a
stage generated from the same cached prefix.

The cross-build's build sysroot is Ubuntu Noble 24.04, while this image uses
Ubuntu Resolute 26.04. These are deliberately distinct environments. The
image verifier now scans every ELF object in the packaged ROCm prefix and
checks direct and transitive `DT_NEEDED` dependencies against libraries
actually present inside the mounted Resolute rootfs, following in-root
symlinks and `$ORIGIN` search paths. This catches missing SONAMEs in the
image that a Noble-only check cannot detect.

This is a filesystem/dependency-presence check. It does not execute the
AArch64 binaries in Resolute, prove all dynamic-loader search-order behaviour,
or establish ROCm functionality or physical MI50 operation.

## Patch-validation command correction — 2026-12-11

The first maintainer-host attempt exposed that Armbian's `kernel-patch`
command is interactive patch authoring, not automated validation. Repeated
`No changes detected` prompts followed by Ctrl-C are an interrupted
authoring session, not a patch-stack pass or failure report.

The patch-only runner now uses the pinned Armbian `kernel-patches-to-git`
command. It creates patch commits in Armbian's isolated kernel worktree and
uses `PATCH_ONLY=yes` to stop before compilation. Both optional push targets
are explicitly blank. Because Armbian's patch-to-Git mode records patch
failures in its output without necessarily returning a nonzero exit status,
the runner validates the new command's log name, source/family selection,
required patch-family evidence, patch-only completion markers, and all
failure indicators with `scripts/verify-armbian-kernel-patch-log.py`.

The verifier has synthetic success, ANSI, failed-patch, nonzero-problem-count,
incomplete-run and interactive-loop regression fixtures in
`tests/test-armbian-kernel-patch-log.py`; the existing CI workflow runs them.
This correction has not yet been exercised against the maintainer's live
Armbian cache. Keep image assembly blocked until the corrected patch-only
run passes and the existing ROCm prefix fingerprint is independently
reproduced and validated.


## Prefix fingerprint compatibility correction — 2026-12-11

The earlier prefix digest included absolute source filenames. The existing
ROCm 6.3.3 prefix was built when its source lived at
`$VOL/Carbide/platform/mi50-arm`; its recorded v1 digest was reproduced
exactly from the original source commit and all nine referenced patch files.
Those ten input blobs are unchanged at the current MI50 PR #9 pin.

New builds write version 2 of the digest using repository-relative path
labels. The verifier accepts the old unversioned manifest only when the
recorded source commit is the exact original `bb2bcf5...`, the expected ROCm
and Armbian versions match, the current script/patch bytes recreate the exact
historical v1 hash, and the validated Carbide adapter supplies the expected
historical submodule label. A direct MI50 invocation without this context
cannot accept the old manifest. The original cache manifest is read-only for
this compatibility path. Synthetic tests cover path independence, v2
acceptance, v1 success, missing/wrong legacy label, wrong source/ref, changed
inputs, duplicate fields, and unsupported digest formats.

## Pipefail-safe grep checks; existing prefix retired — 2026-12-15

ShellCheck 0.12.0 (Arch's current package) reports SC2337 on 32 pipelines of
the form `cmd | grep -q ...` across nine pipefail bash scripts, so Carbide's
pinned-source gate failed on a maintainer host even though CI, which installs
Ubuntu's older ShellCheck, passed. The warning is a real race: `grep -q`, `-m`
and `-L` can exit at the first match, the producer can then die from SIGPIPE,
and `pipefail` reports the whole check as failed. Each such check now feeds grep
with `grep ... <<<"$var"` or `grep ... < <(cmd)`, keeping the same patterns and
failure messages. `tests/test-shell-pipefail-grep.py` (CI step after
ShellCheck) rejects the pattern independently of the installed ShellCheck
version; it found the same 32 sites before the fix and none after.

This change edits `scripts/build-rocm-arm64-cross.sh`, which is a
`PREFIX_INPUTS_SHA` input. The existing unversioned ROCm 6.3.3 prefix
(`MI50_REPO_SHA=bb2bcf5...`) therefore no longer matches any checkout that
contains this change, and image mode will refuse it as intended. Rebuild the
prefix with the `rocm` (or `all`) mode from the new pin; the new manifest uses
the v2 digest. No physical MI50/RK3588 result is implied by this change.


## 2026-12-27 — Armbian linked-worktree source audit correction

The first full local headless build on MI50 source commit
`cc82aff216c9cce86785b89d571647857ef26104` completed Armbian's Linux
6.18.70 kernel compilation and package creation. Its component audit stopped
before recording an artifact or issuing a stage attestation: source discovery
reported that it could not find the pinned Linux checkout.

Inspection of the generated source tree showed that Armbian uses a linked
worktree at
`cache/sources/linux-kernel-worktree/6.18__rockchip64__arm64`; its
`.git` file points into the shared `cache/git-bare/kernel/.git/worktrees`
repository. Docker created that worktree as root, so audit Git commands run as
the host user were rejected by Git's dubious-ownership protection. The prior
auditor also required an `origin` remote, which Armbian's direct-URL fetch
path does not guarantee.

The component auditor now scopes `safe.directory` to each individual Git
command (no global Git configuration change) and recognizes Armbian linked
worktrees only when their exact `HEAD` matches the immutable source pin and
their common Git directory is contained in the dedicated
`cache/git-bare` tree. The selected source URL/ref must still be corroborated
by the kernel build log or U-Boot package metadata. A regression constructs
an Armbian-style bare cache and detached worktree with no `origin`, and
checks both the exact commit and common-directory boundary.

The failed run's kernel build output, source checkout, logs, and audit report
are preserved. The kernel component must be re-audited and attested from those
existing outputs before the boot-chain stage can start. No kernel rebuild,
boot-chain build, firmware build, image assembly, or physical hardware
qualification is implied by this audit correction.

## 2026-12-27 — kernel audit evidence and artifact-path correction

The first Linux 6.18.70 build completed and produced the expected kernel
package archive, but the recovery audit exposed assumptions that did not
match the pinned Armbian framework's actual output layout. These were audit
failures, not evidence that kernel compilation had failed.

The current Armbian archive is written to
`output/packages-hashed/kernel-rockchip64-current_*.tar`; individual Debian
packages are under `output/debs/`. The auditor now searches those output
locations first and retains `cache/packages-hashed/` only as a compatibility
fallback.

Armbian's kernel worktree is linked to `cache/git-bare/kernel/.git` and
does not retain an `origin` URL. Kernel source provenance is therefore
checked using the exact kernel worktree HEAD, the immutable
`KERNELBRANCH=commit:<sha>` in the RK3588 family override, the pinned
framework's `common.conf` mainline-source fallback, and its
`MAINLINE_KERNEL_SOURCE` stable-tree default. The audit no longer expects an
exact fetch URL string in a console log that does not emit one.

The GTT patch is independently verified by reverse-checking the exact
repository patch against the built kernel worktree. The raw component
`command.log` must also record patch application and compilation of
`amdgpu_ttm.o`. The final image stage consumes these passing checks from the
hash-bound kernel audit report instead of repeating brittle grep checks
against the sanitized Armbian build log.

Package inspection uses `dpkg-deb` inside a small Debian Trixie
Docker container. The package file is mounted read-only and the temporary
extraction directory is mounted read-write; the container runs as the host
UID/GID. No `dpkg` or `dpkg-deb` package is required on the Arch host. The
audit container is tooling only and does not install the generated ARM64
kernel package into either the host or the build environment.

The retained kernel output should be re-audited with the corrected source
revision and the original raw `command.log`. Do not repeat the 72-minute
kernel build unless a source, patch, package, configuration, or compile check
fails on its merits. No boot-chain, firmware, final image, or physical
RK3588/MI50 validation is implied until those later gates pass.


## 2026-12-27 — RK3588 U-Boot source-selection audit failure and correction

The first local boot-chain command completed its Armbian/Docker U-Boot build
and package step, but the component audit correctly rejected the result
(8/14 checks passed). The package metadata identified upstream
`https://github.com/u-boot/u-boot.git`, revision
`127a42c7257a6ffbbd1575ed1cbaa8f5408a44b3`, tag `v2026.01`, while the
immutable MI50 pin requires Radxa U-Boot
`https://github.com/radxa/u-boot.git` at
`39cd993e5d6296635438e84f4576b3a9bf76f86e`. The package also lacked the
`idbloader.img` and `u-boot.itb` artifacts required by the RK3588
`spl-blobs` profile. The optional missing `tee-os` Binman blob was not the
cause: U-Boot explicitly reported that those images remained functional.

The pinned Armbian framework explains the mismatch. Its
`orangepi5-plus_use_mainline_uboot` board hook runs after family
configuration and changes current-branch builds to upstream U-Boot
`v2026.01`, switches away from the `spl-blobs` scenario, and removes the
core Rockchip SPL image-writer functions. The earlier MI50 family-file
assignment therefore did not control the effective build.

The correction initially added a numerically late
`post_family_config__900_mi50_restore_pinned_radxa_uboot()` hook. The first
follow-on local attempt showed that re-sourcing the full core RK3588 family
file from this late hook is invalid: that file calls
`enable_extension "rkbin-tools"`, but Armbian has already finalized extension
initialization. The build stopped during main configuration with
`Extension problem: already initialized -- too late to add 'rkbin-tools'`;
U-Boot compilation and package creation did not begin.

The corrected design snapshots the three required core function definitions
(`uboot_custom_postprocess`, `write_uboot_platform`, and
`write_uboot_platform_mtd`) when the userpatch family file is first sourced,
after the core include defines them but before the Orange Pi board hook
unsets them. The late MI50 hook restores those saved definitions directly,
without re-sourcing the core family file or re-entering extension
initialization. It then selects the exact Radxa repository/commit and the
`spl-blobs` scenario and regenerates the target map. The preparation script
and component auditor require the snapshots and each restore operation. The
regression models extension initialization, the Orange Pi board override,
and the MI50 restore in their actual order; it verifies that the original
core postprocessor and both writers are restored and that the extension
manager is not invoked a second time.

Source corrections on `feat/local-headless-bringup`:
- `90f97da6b5f27c4c011e47da635286b801aecc21` — restore pinned Radxa U-Boot
  after the Orange Pi board hook;
- `1341345d2f372c8418c2d281257a6b29e3c097f4` — audit the effective late
  source-selection contract;
- `8db75a3997bb977de99a603a40be086bf4da0509` — fail preparation when the
  late override contract is missing;
- `79a36fe389699a1797cbf1cd28bbaf3ab89f4971` — add a regression for hook
  ordering and restoration;
- `06865e793ba177dce94cfb62a0ac6644667eaf46` — allow the staging helper to
  migrate only the exact prior family override, identified by SHA-256
  `87bf3350cf39e028c05e86ff05dab463eaa52641e29121e0e2ce5f0dab74dd92`;
- `d28f991c67c49c91e93ce61fa2514d74466da785` — preserve that prior file as
  a byte-exact migration fixture;
- `93754c3642417d25543f86e611bd6ab9dfe51fce` — add the migration
  contract to the regression suite;
- `63aed414de3f793df0a3e7cebdb6b6c38b870ecb` — execute the actual extracted
  staging function in a fixture, proving the known prior file migrates and
  unrecognized content remains unchanged and rejected;
- `5cf52a01665c4fc8510e450ae80dccf189fcdb50` and
  `c367179044593994afe697dd88be76e6c8d1f2ae` — correct and refine the
  regression's shell-string handling;
- `2b882b408af4e7bee8436f1e311008ddc44efa7c` — give the migration
  temporary a process-unique `${BASHPID}` suffix;
- `3dbbf09e01990618bb162da528906d025c532f11` — assert that unique suffix
  in the migration regression.

The staged-profile helper previously rejected every mismatch, which would
have blocked recovery because the existing Armbian checkout still contains
the earlier family override. It now upgrades that one exact known file
atomically after verifying its SHA-256. Unknown, manually changed, symlinked,
or non-regular staged files remain fail-closed; no general overwrite option
was added.

The failed boot-chain evidence remains preserved under
`mi50-bringup-runs/local-20261227T195950Z-1619137-1-cc82aff216c9cce86785b89d571647857ef26104/bootchain`.
Do not overwrite or delete it. The next source snapshot was pulled and validated locally on the x86-64
Arch builder. Snapshot `bc5e45020af0a11f574bc3cdbe093b2fc2399625` was clean;
`bash -n scripts/prepare-mi50-bringup-image.sh`,
`tests/test-mi50-headless-bringup-ci.py`, and
`tests/test-mi50-headless-ci-evidence.py` all passed. The staged family
override's SHA-256 matched the exact legacy fixture and was migrated
successfully. The preparation helper then completed profile and provenance
staging in the retained pinned Armbian checkout. No new Armbian component build
has yet started.

The next action is to create a new run directory, copy the preserved kernel
build logs into its kernel evidence directory, re-run the kernel audit with
the new builder/auditor commit but original platform source commit and
four-thread build provenance, issue a new hash-bound kernel attestation, and
verify the new run's kernel gate. Only then may the boot-chain stage start,
using at least six threads. The previous failed boot-chain report/logs remain
untouched. No new U-Boot package, firmware package, final image, physical
board boot, MI50 PCIe/KFD, or GPU runtime validation has been completed.


## 2026-12-28 — RK3588 U-Boot late-hook extension-order correction

The first bootchain attempt under run
`local-20261228T014417Z-1711599` preserved the new run's logs and failed
during Armbian main configuration. The late MI50 hook selected the pinned
Radxa source and commit, but re-sourcing the whole core RK3588 family file
attempted to enable `rkbin-tools` after extension initialization had
completed. Armbian rejected that second initialization and exited before
U-Boot compilation; no U-Boot package or bootchain attestation was produced.
The earlier failed bootchain evidence and the re-attested kernel gate remain
preserved.

The family override now snapshots the three core U-Boot function definitions
while they are available before the Orange Pi board hook unsets them. The
late hook restores those definitions directly, then recalculates the
`spl-blobs` target map. This avoids sourcing the family file twice and
keeps extension initialization single-shot. Static audit and staging checks
verify every snapshot/restore marker, and the regression executes the
initialization, board override, and MI50 restore sequence while asserting
that no second extension initialization occurs. The corrected source
snapshot must pass all local tests and the kernel/bootchain stage gates again
before the U-Boot build is retried. Preserve the failed attempt; do not
overwrite its logs or reports. The bootchain build must still use at least
six threads. No physical Orange Pi or MI50 qualification is implied.


## 2026-12-28 — Radxa U-Boot duplicate-worktree audit disambiguation

The corrected RK3588 late hook completed the local U-Boot build and produced
the pinned Radxa package
`linux-u-boot-orangepi5-plus-current_27.02.0-trunk_arm64__2017.09-S39cd-Pe940-H8535-V9196-B4b06-R448a.deb`.
The package contains `idbloader.img`, `u-boot.itb`, and the SPI loader.
Package metadata records the exact Radxa source URL, commit
`39cd993e5d6296635438e84f4576b3a9bf76f86e`, and pinned ref. The first
post-build audit passed 23 of 24 checks; its only failure was source
discovery reporting two U-Boot worktrees at the same commit.

Inspection showed that both
`cache/sources/u-boot-worktree/u-boot-orangepi5-plus/39cd993e...` and
`.../v2026.01` are linked to the same bare U-Boot cache and both report the
pinned Radxa commit as HEAD. Armbian's worktree registry lists both paths as
prunable and associates the same branch with each. The raw component
`command.log`, however, records the commit-named directory in
`BOOTSOURCEDIR` and in the actual `Compiling u-boot` path. This is an
audit-discovery ambiguity, not a U-Boot compile or package failure.

The auditor now requires those two command-log path records to agree, maps
the exact selected relative path into the pinned Armbian `cache/sources`
tree, verifies its exact HEAD, and passes that path as the only eligible
linked worktree to source discovery. The duplicate directory remains
untouched; the audit does not delete worktrees or select based on directory
sort order. A regression constructs two detached linked worktrees sharing a
bare cache at the same commit, proves unfiltered discovery still fails
closed, and proves the path recorded by Armbian's build log selects only the
worktree actually compiled.

The bootchain audit report now records the raw `command.log` path and
SHA-256. The attestor and stage-gate verifier independently check that
command-log digest and require the file to remain inside the stage evidence
directory. This binds the source-selection evidence to the passing
bootchain attestation. The existing U-Boot package and failed audit remain
preserved; the corrected audit can be rerun against that package without
rebuilding U-Boot. No firmware build, final image, physical board boot, or
MI50 PCIe/KFD qualification is implied by this correction.


## 2026-12-28 — Armbian standalone rkbin cache audit correction

The corrected Radxa U-Boot build and package passed every package, metadata,
binary, and selected-U-Boot-source check. The next audit stopped at source
discovery for the pinned Armbian rkbin repository; it did not report a
bootloader compilation or package failure.

The retained cache uses a different layout from the kernel and U-Boot
sources. Armbian stores rkbin-tools at the canonical
cache/sources/rkbin-tools path as a standalone Git checkout with a
.git directory, not a linked worktree. It has no configured origin
remote. Inspection confirmed that its HEAD and Armbian .commit_id marker
both equal the immutable rkbin pin
4c487a6693403c13d852281edd6a4b883185bebc. The raw component command log
records Armbian fetching that exact rkbin-tools commit, confirming the
checked-out commit, and installing the host tools. The same log records
U-Boot consuming the pinned RK3588 BL31 blob from that checkout.

The auditor now treats this as a distinct, narrowly scoped source layout. It
requires the exact non-symlinked canonical cache path, a self-contained
.git directory, exact pinned HEAD, the installed .commit_id marker,
and unique raw-log evidence for the exact fetched and checked-out commit and
host-tool installation. It also verifies that the committed Armbian
extension patch preserves the pinned rkbin repository default while passing
the immutable ref. Generic source discovery remains fail-closed; no arbitrary
remote-less checkout is accepted. The raw command log is already hash-bound
by the bootchain audit, attestation, and stage-gate verifier.

This is an audit-discovery correction. The existing U-Boot package and all
failed audit reports remain preserved; the corrected audit can be run
against those same artifacts without rebuilding U-Boot. Firmware, final
image, physical Orange Pi boot, MI50 PCIe/KFD detection, and GPU workload
qualification remain outstanding.

Armbian's retained `command.log` contains ANSI CSI color sequences inside the
rkbin fetch, checkout, and installation records. The auditor now removes those
sequences only from an in-memory parsing copy. It never rewrites or normalizes
the evidence file itself; the original byte stream and SHA-256 remain the
values bound by the audit, attestation, and stage-gate verifier.

## 2026-12-28 — boot-chain log and DDR payload evidence

The boot-chain audit distinguishes the short Armbian build-wrapper log from
the raw `command.log` captured by `tee`. Runtime selection of the
`spl-blobs` scenario, the U-Boot compile-stage marker, and the pinned BL31
input are checked in the ANSI-normalized parsing copy of `command.log`; the
original bytes remain unchanged and hash-bound.

Armbian's pinned RK3588 family configuration supplies the DDR blob default.
For the pinned Radxa U-Boot revision
`39cd993e5d6296635438e84f4576b3a9bf76f86e`, `tools/rkcommon.h` defines the
Rockchip init-data offset as four 512-byte sectors (2048 bytes), and
`tools/rkcommon.c` copies the rksd init input verbatim after that header.
The audit now verifies that the exact pinned rkbin DDR blob bytes occur at
that offset in the packaged `idbloader.img`. This is artifact-level evidence
of the selected DDR input, not an inference from the presence of the package
or a log filename. No U-Boot rebuild is needed to re-run this audit against
the preserved package.

## Bootchain attestation digest validator correction

The bootchain audit now passes all 38 checks against the preserved U-Boot
package and raw Armbian command log. The first attestation attempt exposed a
validator bug: the helper used the 40-hex Git commit-ID predicate for a
64-hex SHA-256 command-log digest. The attestor now keeps those formats
separate and validates the command-log digest with an exact 64-hex check.
A synthetic bootchain-attestation regression verifies that the helper accepts
the valid digest and records the same command-log path and hash.

This is an attestation-helper correction only. The bootchain package, passing
audit report, and raw logs remain unchanged; there is no reason to rebuild
U-Boot or rerun the bootchain audit. Resume with the corrected attestor from
the new source snapshot, but pass the original builder commit recorded in
the audit report (ce0bbc45cf51c8503e145743a92b00462433efde) to
--builder-commit. The validator-fix commit is
c48ff70e4a749d6b2f7b5ac298c0f01c14b63c78; it is the source containing the
corrected attestor and regression test, not a replacement for the build
provenance already recorded in the audit. At the latest check, standard CI
and optional gfx906 compile checks for the fix commit were queued. This fix
does not constitute firmware, final-image, physical-board, or MI50 runtime
qualification.


## 2026-12-28 — firmware OCI-cache provenance audit correction

The firmware component command completed and Armbian retrieved
`armbian-firmware-full` from its remote OCI cache. The retained package is
780,099,676 bytes with SHA-256
`c7314603091b01ee2e4a59fd7f700df8a61215e05863805285a6bad9771e252c`.
Its Debian control metadata identifies package `armbian-firmware-full`,
architecture `all`, and original artifact key
`1-SA0fd4-SM6569-Bfc71-R448a`. Package inspection found the Vega 20 firmware
set, including the engine, SDMA, security, video and IP-discovery blobs.

The first firmware audit stopped because Armbian did not materialize local
Git checkouts for either firmware repository on this cache-hit route. That is
a source-discovery mismatch, not a package-build failure. The saved raw
`command.log` records the Armbian firmware commit
`0fd4fb898218bca0624868aedefa4c1ed87570d3`, Linux firmware tag
`20261224` resolved to
`6569e83cfaab540272bc7ae4a28957a00e9f8d1a`, the remote-cache retrieval,
and OCI manifest digest
`sha256:4d2f92dc922c5f4af72a0c0cbacd2971e03c986414968bb4a9fa7164765f954f`.
The framework packaging hash recorded in the cache descriptor is
`fc71753d4eee560a`.

The auditor now distinguishes verified remote-cache retrieval from local
source compilation. Cache-backed acceptance requires the full manifest source
revisions and packaging hash, the artifact tag's source/hash prefixes, the
matching Debian `Armbian-Original-Hash`, the cache retrieval markers, and
the manifest digest. The source-checkout path remains strict and unchanged. Both
paths inspect and hash the package's Vega 20 payload. Firmware `command.log`
is additionally hash-bound through the audit, attestation and stage-gate
verifier. The existing package and logs are reused; this correction does not
rerun the firmware build. No final image, physical Orange Pi boot, MI50 PCIe/KFD
detection, or GPU workload qualification is implied.

## 2027-01-01 — Kernel patch audit and incremental TTM rebuild correction

The retained local kernel run
`local-20270102T054201Z-990437-1-aa51dc60893fef128100cb10b551eaf6f885b78c`
produced the pinned kernel package, but its audit failed two checks and no
kernel attestation was created. The final Linux worktree contains the
non-coherent write-combined GTT implementation and the Vega20 PCI/BAR/MCBP
diagnostics. Armbian's command log records the Vega20 source patch and
compilation of `amdgpu_virt.o` and `amdgpu_device.o`; it did not record a
current-run compilation of `amdgpu_ttm.o`. The retained TTM object timestamp
is later than the patched source timestamp, but that alone is not accepted as
proof of the packaged object's contents.

The pinned Armbian framework calls `kernel_post_patching` after applying all
kernel patch series and before configuration/build. The MI50 extension now
uses that hook to verify the GTT source marker and refresh only the TTM source
mtime, forcing the incremental build to compile the patched object without
deleting the cache. The auditor also validates the Vega20 diagnostic additions
in the final source rather than requiring a reverse-patch check whose context
can be changed by later kernel patches. Regression checks cover both behaviors.

The previous run, package, logs, audit report, and source/build caches remain
preserved. It is not resumable because it has no passing kernel attestation.
The next run must use the corrected source snapshot and produce a fresh kernel
stage audit before boot-chain work can begin. No physical Orange Pi boot,
MI50 PCIe/AMDGPU probe, KFD, ROCm, or workload qualification is implied.

## 2027-01-01 — Exact migration of the pre-TTM-hook MI50 extension

The fresh kernel-stage attempt
`local-20270102T063638Z-1027063-1-04aa9d4b672ac5329a48e6fa29721735c4906f25`
passed source-pin, CI-evidence, Armbian-cache, and active external
containerd-root validation, then stopped during preparation before kernel
compilation. The existing staged `userpatches/extensions/mi50-amdgpu.sh`
was from platform commit
`aa51dc60893fef128100cb10b551eaf6f885b78c`, before the
`kernel_post_patching` hook that forces a rebuild of the patched
`amdgpu_ttm.o`.

The staged extension SHA-256 was
`1a2fb34d96b1053d380287806c8ea2b07d0f3e296d1af080457ae32d9a6407d0`, exactly matching the file at that commit. The
current committed extension is different and contains the TTM invalidation
hook. Preparation now recognizes only that exact historical extension digest
and atomically stages the current extension through the existing
`stage_file` migration path. All other unknown, changed, symlinked, or
non-regular staged files remain rejected.

A byte-exact historical fixture and a regression execute the actual extracted
staging function: the known revision must migrate to the current extension,
while an arbitrary modified copy must remain unchanged and be rejected. The
failed run and existing Armbian cache remain preserved. After exact-head
standard CI passes, rerun the launcher to create a new run and build/audit the
kernel stage; do not resume the failed attempt because it has no kernel
attestation. Boot-chain, firmware, final-image, and physical Orange Pi/MI50
qualification remain gated on their preceding evidence.

## 2027-01-01 — Kernel artifact cache bypass and freshness gate

The first complete local kernel-stage invocation after exact-commit CI passed
ran the Armbian Docker wrapper successfully but failed four log-evidence
checks: the GTT patch marker, patched TTM compile marker, Vega20 diagnostic
patch marker, and both Vega20 object compile markers were absent. The
kernel package SHA-256 matched the package from the earlier pre-TTM-hook
attempt, and the Docker build wrapper completed in seconds. Together these
observations identify an Armbian kernel artifact-cache reuse path: the
artifact layer can return a previously packaged kernel before it calls
`compile_kernel`, which means the kernel patch series and
`kernel_post_patching` invalidation hook are not run for that attempt.

The kernel component command now passes `ARTIFACT_IGNORE_CACHE=yes` to
Armbian. This bypasses only Armbian's completed kernel-package artifact cache;
the existing Git source and incremental object caches remain available, so
the pinned kernel source is patched and the invalidated `amdgpu_ttm.o`
is rebuilt without deleting cache data. Boot-chain and firmware stages retain
their existing cache policy.

Before invoking Armbian, the runner now copies any existing matching kernel
package cache artifacts into the new run's `kernel/prebuild-cache/` tree,
verifies each copy against its SHA-256, and records a manifest. The kernel
auditor independently requires the selected package artifact's modification
time to be newer than that run's `build-start.marker`. A cache hit or stale
package therefore fails closed even if other source checks pass.

The failed run `local-20270102T064733Z-1028249`, its 30/34 audit report,
command/build logs, and original package remain retained. Do not resume that
run: it has no valid kernel attestation. After the new source commit passes
the exact-commit CI gate, launch a fresh one-shot run. Its next kernel audit
must show the cache-bypass build's patch/object log evidence and the
current-run artifact freshness check before boot-chain Stage 2 can begin.
No physical Orange Pi boot, MI50 PCIe/AMDGPU probe, KFD, ROCm, or workload
qualification is implied by the kernel package audit.

## 2027-01-02 — Exact migration of the TTM-only MI50 extension

The fresh local attempt `local-20270102T071347Z-1067959` passed exact-head
standard CI evidence and builder/containerd preflight, then stopped during
staging before kernel compilation. Investigation found that the prior
committed extension at platform revision
`4b53d010d7cd42de27a578560355da3037dbd9c9` contains the TTM-only
`kernel_post_patching` invalidation hook, but predates invalidation of the
Vega20 `amdgpu_virt.o` and `amdgpu_device.o` objects.

That exact extension revision has SHA-256
`d96b04dc450698d6821e74868cb069bd326ae2b6be678644781db61a8713ffe5`.
The staging migration now accepts this digest in addition to the previously
recognized pre-TTM revision, and atomically replaces either known revision
with the current extension that invalidates all three patched translation
units. Byte-exact fixtures exercise both migrations. Unknown modifications,
symlinks, and non-regular staged paths remain rejected and preserved.

This correction changes only the safe staging migration; it does not bypass
kernel source, object freshness, raw compile-log, package freshness, or
attestation checks. The stopped local run and all Armbian caches remain
preserved. A new exact-head CI run must pass before another local attempt.

The first exact-head contract run exposed a documentation/provenance assertion:
the migration regression requires the full prior commit SHA in the staging
script, while its comment initially used only the abbreviated revision. The
staging comment now records the full SHA; the fixture digest and fail-closed
migration behavior are unchanged.

## 2027-01-02 — Firmware fetch-log verbosity correction

The retained run
`local-20270102T082627Z-1162386-1-67ae2b90e2cbccdce4c233a6f9f30491e49d0301`
has passing kernel and boot-chain attestations. Its firmware package is
780,099,676 bytes with SHA-256
`c7314603091b01ee2e4a59fd7f700df8a61215e05863805285a6bad9771e252c`.
Firmware audit revalidation reached 19/21 checks; the two failures were the
Armbian firmware source-log assertion and its dependent audit-execution check.

The pinned Armbian framework emits `Fetched revision` through
`display_alert` at the `git` verbosity level. That level is deliberately
suppressed from normal terminal and logfile output unless `SHOW_GIT=yes`,
so requiring the line in captured `command.log` was invalid. The auditor now
treats it as optional and rejects it only when present and contradictory.
Immutable evidence remains required: the selected source marker/ref in the
command log, the canonical cache directory and standalone Git object
database, the exact commit object, the matching `.git/FETCH_HEAD` repository
URL and resolved commit, and Armbian's recorded `do_checkout=no` behavior.
Linux firmware still requires the exact pinned checkout and clean worktree.
The regression fixture omits the suppressed verbosity lines and verifies
that a contradictory verbose revision is rejected.

This changes only the evidence matcher and its tests. It does not modify the
firmware package, source cache, build logs, original failed `audit.json`, or
retained run directory. Exact-head standard CI must pass before writing a new
`audit-revalidated.json`, creating the missing firmware attestation and
building the final image. The successful image is then boot-tested with a
pinned `clanker-rkqemu` revision. Emulator results remain distinct from
physical Orange Pi 5 Plus/MI50 qualification.


## 2027-01-02 — Retained headless image-stage recovery checkpoint

The retained local run
`local-20270102T082627Z-1162386-1-67ae2b90e2cbccdce4c233a6f9f30491e49d0301`
now has passing kernel, RK3588 boot-chain and firmware stage gates. The
firmware re-audit at auditor commit
`0415ca3cdfd63010fecad2fcafe731f4e47630e2` passed all 26 checks and its
attestation records the original platform/builder commit
`67ae2b90e2cbccdce4c233a6f9f30491e49d0301`, Armbian framework
`3342199060c4d79079e2bca39b31ef089697429a`, runner
`local-hela-hpprobook`, attempt 1 and six build threads.

Exact-commit free-CI run
[53281987893](https://github.com/HelaFaye/mi50-arm/actions/runs/53281987893)
completed successfully on
`fix/firmware-source-pin-evidence-20270102@0415ca3cdfd63010fecad2fcafe731f4e47630e2`.
The four required jobs all concluded successfully: `checks`, ARM64 QEMU
discovery/KFD/Resolute support paths, ARM64 AMDGPU TTM object compilation,
and the ARM64 Resolute image customizer. The locally retained CI evidence is
`mi50-bringup-ci-evidence/53281987893-0415ca3cdfd63010fecad2fcafe731f4e47630e2.json`,
SHA-256
`ce12e2aa35dc80cd4b50468a8794c0ea594f0b0fd74b6b43206f454190a38a64`.

The image-host preflight passed the cache-reuse threshold with approximately
85 GiB free, 30.7 GiB RAM and 16 online CPUs. The dockerd-selected containerd
root was verified as
`/run/media/hela/19c7eeb5-52f1-4c37-8483-e37745655fc7/containerd-root`;
Docker's data root and containerd store share the builder filesystem. These
are pre-image-attempt measurements, not a current free-space measurement.

The pre-existing Dec 27 Armbian image set (raw image, compressed image,
Armbian sidecar, checksums and notes) was moved without modification to
`mi50-bringup-runs/<run>/pre-image-output-archive-0415ca3cdfd6/`.
Its six files passed the retained `SHA256SUMS` check after the move.

An Armbian image assembly attempt then reached Armbian's own
`TARGET-REACHED: Done building image [orangepi5-plus]` marker. Its log is
`output/logs/log-build-62f0e7cf-f44b-4197-8c32-5a4d3fb1f3df.log.ans`.
Armbian copied a new raw candidate,
`output/images/Armbian-unofficial_27.02.0-trunk_Orangepi5-plus_resolute_current_6.18.70_minimal.img`
(4,852,809,728 bytes as last observed), plus its `.sha` and `.txt`
sidecars. This confirms Armbian reached its internal image-completion marker;
it does **not** mean the outer MI50 image runner, its read-only rootfs audit,
compression, final manifest, or image attestation completed. The candidate
has not yet passed `verify-mi50-bringup-image.sh`, emulation, or physical
hardware testing.

The outer image-stage workspace remains in an incomplete state and must be
recovered before another invocation:

- The pinned Armbian worktree remains at the exact framework commit and
  canonical origin, but has only the two expected temporary modifications:
  `extensions/rkbin-tools.sh` and `lib/functions/host/mountpoints.sh`.
  Both `git apply --reverse --check` operations passed against the
  corresponding committed MI50 patches.
- Armbian `.tmp` is still mounted read-write on `/dev/loop0` from the
  24 GiB sparse scratch image
  `ArmbianOPi5P/mi50-bringup-tmp-0415ca3cdfd63010fecad2fcafe731f4e47630e2.ext4`.
  The mounted filesystem reports 32 KiB used and contains only
  `lost+found` at its top level.
- Process inspection found no active image runner, Armbian compile, or
  Docker container; `fuser` showed only the kernel mount. The persistent
  dockerd/containerd daemons are running normally.
- Do not start another build, detach the loop device, or remove the scratch
  file until the mount is cleanly unmounted and both exact temporary patches
  have been reversed. Verify the worktree is clean and the loop device no
  longer references the scratch file before removing that temporary disk.

A latent wrapper issue was also identified in this pinned source: 
`scripts/ci-build-mi50-bringup-image.sh` reads `KERNEL_LOG_TEXT` in its
retired-HDMI-patch guard without assigning the variable. Under the script's
`set -u`, a caller must currently supply
`KERNEL_LOG_TEXT=<run-dir>/kernel/armbian-build.log` or the wrapper can
terminate at that check. The observed mounted-workspace state does not prove
that this issue caused the earlier incomplete attempt; its exact termination
point was not captured.

Next steps: recover the idle mounted workspace without deleting caches;
preserve and hash the new raw candidate; run the read-only image verifier;
then either complete final manifest/compression staging from that verified
candidate or rerun image assembly only after a fresh storage check. Keep
physical hardware validation `not_tested` until the exact raw image SHA-256
is exercised on the Orange Pi 5 Plus with the MI50.
