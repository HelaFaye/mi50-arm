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

## Headless MI50 bring-up: staged CI pipeline

### Local build (no runner)

The four stages also run on a local machine with
`scripts/run-mi50-bringup-image-local.sh`. It runs `kernel`, `bootchain`,
`firmware` and `image` in order. Each stage keeps its own audit, and each
stage gate binds to this machine's `/etc/machine-id`. The launcher needs:

- a clean, committed checkout;
- Docker usable by the current user;
- sudo authorization refreshed with `sudo -v` (a keepalive renews it without
  prompting);
- 50 GiB free under `MI50_BUILDER_ROOT` (default `~/mi50-builder`).

```bash
sudo -v
MI50_BUILDER_ROOT=/path/to/builder ./scripts/run-mi50-bringup-image-local.sh --check-only
MI50_BUILDER_ROOT=/path/to/builder ./scripts/run-mi50-bringup-image-local.sh
```

Results land under
`$MI50_BUILDER_ROOT/mi50-bringup-runs/local-<UTC time>-<pid>-1-<commit>/`, one
directory per stage, with the image manifest and audits in `image/`. Nothing
is flashed.

The headless diagnostic image has a separate manual-only workflow named
**MI50 headless bring-up image**. It is independent of the KDE desktop image
and does not build or install the ROCm userspace payload. It uses the
dedicated self-hosted mi50-image-builder runner and persistent builder root
at /mnt/mi50-builder.

The pipeline is deliberately sequential because all component jobs reuse
one pinned Armbian checkout, its source/package caches, and the same Docker
temporary workspace:

1. **Kernel:** runs Armbian's kernel artifact command with the MI50 AMDGPU
   extension and audits the kernel package, config, module, source checkout,
   and non-coherent GTT patch evidence.
2. **Boot chain:** runs Armbian's uboot artifact command and audits the
   mainline U-Boot package/metadata, the mainline TF-A checkout, the pinned
   Armbian rkbin checkout and RK3588 DDR blob, and the tpl-blob-atf-mainline
   boot scenario. Armbian's Orange Pi 5 Plus board hook selects mainline
   U-Boot and TF-A by tag; the family override's per-branch hook pins both
   tags to exact commits and stops if Armbian changes that selection.
   `ARMBIAN_FIRMWARE_BRANCH` is read-only once Armbian's main configuration
   runs, so the bring-up profile (`config-mi50-bringup.conf`) and the
   firmware stage's command line set it instead of the family override.
3. **Firmware:** runs firmware-full and audits the selected Armbian
   firmware commit object (Armbian archives it by SHA without checking it
   out), the exact Linux firmware checkout, both selected refs and resolved
   commits, the full firmware package, and Vega20 firmware files. This
   command uses Armbian's no-board artifact path, so both firmware refs are
   passed explicitly instead of relying on the board profile.
4. **Image:** verifies all three prior stage attestations, builds the
   headless Resolute image using the retained Armbian artifact cache, and
   runs the read-only rootfs/image-integrity verifier.

Every component stage retains its Armbian log, structured audit report,
package digest, and an attestation containing the MI50 commit, Armbian
framework commit, source-pin manifest digest, run ID/attempt, and a hashed
runner-machine identity. These are SHA-256-bound attestations, not
cryptographic signatures. The next stage rejects missing, failed, stale, or
mismatched evidence. The final image job repeats those checks before
assembly. Runner name and machine fingerprint must match across all jobs;
if GitHub schedules a job on another machine, the pipeline fails closed
rather than silently using a different workspace.

The workflow is manual-only, serializes use of the image-builder pool, and
has read-only repository permissions. It does not publish a GitHub release
or prerelease. The raw and compressed image, checksums, and manifest remain
on the persistent builder; compact stage reports and logs are also uploaded
as workflow artifacts. No physical Orange Pi/MI50 test is performed by
these CI jobs.

**Dispatch and runner status (2026-12-27):** PR [#30](https://github.com/HelaFaye/mi50-arm/pull/30)
merged the workflow to the default branch `main` at commit
[`9774a18138f35c9d14da9d0838f98688ae65f287`](https://github.com/HelaFaye/mi50-arm/commit/9774a18138f35c9d14da9d0838f98688ae65f287).
GitHub reports the **MI50 headless bring-up image** workflow as active.
Manual run [#3](https://github.com/HelaFaye/mi50-arm/actions/runs/52102294078)
was dispatched with `main` selected at source commit
`6fa1dfe51b107de60c3aadbc65df94ae3a27462b`. Its input-validation job passed.
The kernel job [161105906820](https://github.com/HelaFaye/mi50-arm/actions/runs/52102294078/job/161105906820)
is still queued with labels `self-hosted`, `linux`, `x64`, and
`mi50-image-builder`; GitHub reports `runner_id: 0` and an empty
`runner_name`.

The repository's **Settings → Actions → Runners** page was inspected
read-only on 2026-12-27 and displayed **“There are no runners configured.”**
This confirms that the repository has no registered self-hosted runner for
the job to use. The blocker is runner provisioning/registration, not a slow
kernel build, the workflow's validation, or the current standard CI. No
component build or component audit has started, and no image has been
assembled or published.

To dispatch manually, select `main` as the workflow dispatch ref.
The maintainer has rejected operating a self-hosted runner. Do not provision
or register one, and do not dispatch another run using this current workflow:
run #3 cannot progress without a runner that the maintainer does not intend
to host. The image CI path is blocked pending migration to a managed,
ephemeral runner service. This does not require building or publishing the
desktop KDE image.

### Managed ephemeral runner evaluation — 2026-12-27

Ubicloud is a candidate managed GitHub Actions runner provider; it is not yet
approved or integrated. Its documented `ubicloud-standard-16` runner is
Ubuntu 24.04 x64 with 16 vCPUs, 64 GiB RAM, and 300 GiB disk, exceeding this
pipeline's documented 24 GiB RAM and 120 GiB persistent-workspace requirements.
Ubicloud provisions a clean ephemeral VM for each job and deletes the VM and
its block storage after the job. It does not require the maintainer to operate
a runner host.

A safe first migration would put kernel, boot-chain, firmware, and image
build/audit commands into sequential steps of one job on that ephemeral VM.
This preserves the current shared Armbian checkout, artifact cache, run
directory, runner identity, and component attestations. The job timeout is
360 minutes; the combined four-stage duration is unknown because no stage has
ever started. Do not claim this architecture fits the timeout until the first
measured run. If it exceeds six hours, design and verify explicit durable
inter-stage storage before splitting work across ephemeral jobs.

Ubicloud requires installing its GitHub App and adding a valid payment card.
It documents a $2.50 monthly credit; the 16-vCPU standard runner is
$0.010/minute (approximately 250 minutes against an unused monthly credit).
Premium 16-vCPU capacity is $0.016/minute and is enabled by default for new
accounts; premium must be disabled to constrain the selected rate. Actual
usage beyond the credit is billable. No provider account, app installation,
payment method, or workflow migration has been created or authorized.

Output retention also needs a deliberate decision. The final image step copies
the compressed `.img.zst`, checksums, manifest, and logs into the uploaded
workflow artifact. GitHub Free includes 500 MiB of shared Actions artifact /
Packages storage. Measure the compressed image before relying on that
destination; any overage may incur storage charges. Do not silently publish a
public GitHub Release or send the image to an external bucket. Preserve the
current no-publication policy until the user explicitly authorizes a transfer
destination and its access model.

The current manual run #3 remains queued on the absent self-hosted label set.
Do not duplicate it or change the workflow to a third-party provider until
that provider and its billing / access terms are approved.

The first component stage requires at least 50 GiB free in the builder root;
subsequent component stages require 20 GiB. The final image builder still
requires 50 GiB free at image-stage entry. Consequently 50 GiB is not a
claim about the full pipeline's total capacity: retained Armbian sources,
packages, and stage caches consume additional space. The first successful
run must measure actual peak usage before a smaller capacity requirement is
documented. Reserve at least 8 GiB RAM; 24 GiB or more remains preferable
for kernel compilation.

## Preferred build path: run locally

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
version-checked patch to the isolated Armbian checkout so Linux bind-mounts
`.tmp` from a dedicated host workspace mounted with `dev,exec,nosuid`. The
external filesystem and Docker data-root retain their original mount flags.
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
source ref and the family override SHA-256.

The kernel audit and the image stage also require the log to show where that
commit came from: either Armbian fetching it from the pinned URL (`Fetching
SHA1 of 'commit' …`), or, when the commit is already in the run's local clone
(for example after an earlier attempt failed before compiling), Armbian's
`CACHEHIT: Git commit/sha1 already checked out [ kernel:… commit:<sha> ]` line
together with `git --no-pager checkout -f -q <sha>`. A commit ID names its
content, so both give the same source tree; the audit records which path it
saw as `kernel_source_path`.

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

## Optional GitHub self-hosted runner

A permanent GitHub self-hosted runner is an alternative for maintainers who
want Actions to execute the image build automatically. It is not needed for
the one-shot local process above.

Register one dedicated repository-level self-hosted runner with all of these
labels:

- `self-hosted`
- `linux`
- `x64`
- `mi50-image-builder`

The pipeline assumes exactly one online runner has the `mi50-image-builder`
label. The ROCm prefix is kept on persistent local storage between the
`rebuild_rocm` and `rebuild_image` jobs. Do not register multiple machines with
this label unless the workspace is moved to a shared, safely locked filesystem.

Use any Docker-capable x86-64 Linux host as the builder host; Ubuntu 24.04 is
a convenient reference. It needs at least 24 GiB RAM, 120 GiB free on the
builder filesystem, and a working Docker daemon. If Docker's data-root is on
a separate filesystem, leave at least 50 GiB free there for the Armbian image
and named cache volumes. When Docker's containerd image store has its own
root, require 50 GiB free on that root and 10 GiB on a distinct Docker
data-root; set `MI50_CONTAINERD_ROOT` to the active root after switching the
Docker profile. The runner must have Docker access plus non-interactive
sudo permission for host-side loop-device attachment and `mount`/`umount`
operations used by the read-only image audit.

Standard GitHub-hosted public Linux runners currently provide 16 GiB RAM and
14 GiB SSD, so they cannot run this full image builder: they fall short of both
the documented memory and persistent-storage requirements. The dedicated image-builder runner may use Arch or another Docker-capable
Linux distribution; the Armbian build itself runs inside its Debian Trixie
container. Ordinary GitHub
Actions CI still runs the source, static, native ARM64 customizer, gfx906
code-generation, and patched-kernel-object checks. The full rootfs/image
assembly and prerelease publication remain gated on the dedicated persistent
builder. See [GitHub-hosted runner specifications](https://docs.github.com/en/actions/reference/runners/github-hosted-runners).

Install the host prerequisites once:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  build-essential cmake ninja-build clang llvm lld gfortran-aarch64-linux-gnu \
  mmdebstrap qemu-user-static binfmt-support \
  python3 python3-venv python3-dev pkg-config \
  git curl wget rsync patch zstd xz-utils \
  libdrm-dev libelf-dev libnuma-dev libzstd-dev zlib1g-dev \
  libxml2-dev libedit-dev libncurses-dev libffi-dev libssl-dev \
  libtinfo-dev libpciaccess-dev liblzma-dev \
  fdisk e2fsprogs util-linux file jq gh docker.io docker-buildx
```

Docker Engine and Buildx are required for the image stage. Start the Docker
daemon and confirm the runner account can run `docker info` without sudo.
The workflow checks Docker access and the configured Docker/containerd
storage capacity before building. The host's Clang/LLVM, `mmdebstrap` or `debootstrap`, and
`qemu-aarch64-static` or `qemu-aarch64` remain necessary for the separate
ROCm cross-build; the Armbian image-stage host dependencies live in the
Debian Trixie build container.

Mount a dedicated persistent filesystem at the builder path; a directory
on the system root filesystem is not sufficient because the cross-build
requires an external writable mount. Confirm `findmnt -T` reports that
dedicated mount, then grant ownership to the runner account:

```bash
sudo mkdir -p /mnt/mi50-builder
sudo chown RUNNER_USER:RUNNER_USER /mnt/mi50-builder
```

The default path is `/mnt/mi50-builder`. To use another mount point, create the
repository Actions variable `MI50_BUILDER_ROOT` with that absolute path. Keep
this workspace dedicated to this repository and this runner; do not point it
at a directory containing unrelated Armbian work.

Because this runner executes repository build scripts, has access to the
Docker daemon (effectively root-equivalent), and uses sudo for loop-mount
operations, keep it dedicated to trusted maintainers and do not accept
untrusted pull-request workloads on it.

## Optional Actions rebuild

The manual Actions workflow requires one dedicated self-hosted runner with
the `mi50-image-builder` label and the persistent builder filesystem
described above. It is not a prerequisite for local builds. Open
**Actions → MI50 Resolute image rebuild → Run workflow** only after that runner
is online.

- `rebuild_rocm = true` rebuilds the pinned ROCm 6.3.3 ARM64 runtime and BLAS
  prefix, then builds the Armbian image.
- `rebuild_rocm = false` reuses the existing
  `$MI50_BUILDER_ROOT/ArmbianOPi5P/build/cache/mi50-arm64-cross/target-rocm`
  prefix and rebuilds only the Armbian kernel/rootfs/image.
- `armbian_ref` defaults to Armbian framework commit `3342199` (December 24,
  2026), adopted with Linux 6.18.70; see "Kernel and framework pin" below.
  Changing it is an explicit framework update; the
  kernel patch directory and supported kernel branch must be reviewed when
  moving to a different Armbian/kernel baseline.

The build is split into separate jobs because GitHub Actions caps a job at
360 minutes. Both jobs use the one labelled self-hosted runner and its
persistent build directory.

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
