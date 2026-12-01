# MI50 Resolute image CI

Ordinary GitHub Actions CI runs on pushes and pull requests. The expensive
full-image build is intentionally **not** triggered automatically by pushes:
the preferred path is the one-shot local script below. The separate
`MI50 Resolute image rebuild` workflow is manual-only and is available when a
dedicated self-hosted image-builder runner has been configured.

The raw image is approximately 15.59 GiB, and a complete build needs at least
24 GiB RAM plus 120 GiB free persistent storage at startup. An image-only
rebuild that reuses an existing validated ROCm prefix requires 40 GiB free.
Standard public GitHub-hosted Linux runners do not meet those resource
requirements. The Docker-free native Armbian image build must run on an
Armbian/Debian 13 (Trixie) host, as specified by the
[official Armbian build requirements](https://docs.armbian.com/build-framework/getting-started/).
Docker is not required when using that supported native host.

## Preferred build path: run locally

A permanent GitHub self-hosted runner is **not required**. The preferred path
for the first image is a one-shot build on a maintainer's own x86-64 Linux
workstation with at least 24 GiB RAM and 120 GiB free persistent storage.

From a clean, committed checkout of this branch, first run the
non-destructive preflight:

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
`MI50_BUILDER_ROOT` is omitted. The `all` and `rocm` modes require 120 GiB
free at startup; `image` mode requires 40 GiB free when reusing a completed
ROCm prefix. The script checks RAM, disk space, architecture, toolchain,
native Armbian prerequisites, ARM64 binfmt/QEMU execution, loop-mount
permissions, and gfx906/AArch64 compiler targets before starting an expensive
build. It refuses a dirty checkout so the artifact's source commit is
unambiguous.

Armbian is invoked with `PREFER_DOCKER=no` and runs directly on the host. It
uses sudo for the privileged build and image operations; Docker Engine, a
Docker daemon, and a separate Docker storage filesystem are not needed. The
launcher checks non-interactive sudo access for loop-device attachment and
read-only mount/unmount operations (`losetup`, `mount`, and `umount`). Run
`sudo -v` before the build to refresh your authentication ticket. Do not
configure blanket passwordless sudo.

The `all` mode builds the ARM64 ROCm/HIP core prefix, then assembles and audits
the Armbian image. It uses the same underlying build and verification scripts
as GitHub Actions. The build may take several hours; the LLVM stage is the
longest part. Build parallelism defaults to four jobs and can be changed with
`MI50_BUILD_JOBS` and `MI50_LLVM_JOBS`.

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

The `--publish` option checks that the build commit is visible in the target
GitHub repository, then uploads the split image, checksums, manifest, download
instructions, and Armbian build log as a GitHub prerelease. It does not promote
the artifact beyond alpha: beta and release-candidate promotion require the
hardware evidence specified in [RELEASE-READINESS.md](RELEASE-READINESS.md).

Other modes are available:

- `rocm` builds only the ARM64 ROCm/HIP prefix.
- `image` reuses a previously built prefix only when its provenance manifest
  matches the current build inputs, then assembles and audits the image.
- `--no-publish` explicitly keeps the result local.

The local script does not install host dependencies, repartition disks, or
modify system boot configuration. Prepare the build filesystem and install
the listed tools first. The Docker-free native image-build host must be
**Armbian or Debian 13 (Trixie), x86-64**, matching the
[official Armbian requirements](https://docs.armbian.com/build-framework/getting-started/).
On that supported host, Armbian can install its native build dependencies
through apt.

**Arch Linux is not a supported native Armbian build host.** The upstream
`NO_HOST_RELEASE_CHECK=yes` switch only bypasses the host-release guard, and
`OFFLINE_WORK=yes` suppresses dependency installation; neither makes Arch
a supported host nor supplies the expected Debian host environment. This
project deliberately rejects those bypasses. Do not install `dpkg` merely
to get past the preflight: the issue is the unsupported host environment,
not one missing executable.

The cross-build accepts either `mmdebstrap` or `debootstrap`, and either
`qemu-aarch64-static` or `qemu-aarch64`. The ROCm-only cross-build mode can
run independently of the Armbian image stage; native image assembly must be
run later on the supported Armbian/Debian 13 host.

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

Use Debian 13 (Trixie) x86-64 as the builder host. It needs at least 24 GiB RAM and
120 GiB free space on the filesystem containing the builder root. Docker is
not required. The runner must have native sudo access for the Armbian build
and non-interactive sudo permission for loop-device attachment and
`mount`/`umount` operations used by the build and read-only image audit.

Standard GitHub-hosted public Linux runners currently provide 16 GiB RAM and
14 GiB SSD, so they cannot run this full image builder: they fall short of both
the documented memory and persistent-storage requirements. The dedicated
native image-builder runner must use Armbian/Debian 13 (Trixie), not Arch or
another unsupported distribution. Ordinary GitHub
Actions CI still runs the source, static, native ARM64 customizer, gfx906
code-generation, and patched-kernel-object checks. The full rootfs/image
assembly and prerelease publication remain gated on the dedicated persistent
builder. See [GitHub-hosted runner specifications](https://docs.github.com/en/actions/reference/runners/github-hosted-runners).

Install the host prerequisites once:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  build-essential cmake ninja-build clang llvm lld \
  mmdebstrap qemu-user-static binfmt-support \
  python3 python3-venv python3-dev pkg-config \
  git curl wget rsync patch zstd xz-utils \
  libdrm-dev libelf-dev libnuma-dev libzstd-dev zlib1g-dev \
  libxml2-dev libedit-dev libncurses-dev libffi-dev libssl-dev \
  libtinfo-dev libpciaccess-dev liblzma-dev \
  fdisk e2fsprogs util-linux file jq dpkg-dev arch-test gh
```

Docker is not installed or used. Armbian builds natively and escalates through
sudo. Confirm that the host's `clang --print-targets` includes `AMDGPU`,
and that `qemu-aarch64-static`, `llvm-objcopy`, `llvm-strip`, `dpkg`,
`dpkg-architecture`, and `arch-test` are available. The workflow checks
these prerequisites before building.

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

Because this runner executes the repository's build scripts directly on the
host and uses sudo for Armbian and loop-mount operations, keep it dedicated to
trusted maintainers and do not accept untrusted pull-request workloads on it.

## Optional Actions rebuild

The manual Actions workflow requires one dedicated self-hosted runner with
the `mi50-image-builder` label and the persistent builder filesystem
described above. It is not a prerequisite for local builds. Open
**Actions → MI50 Resolute image rebuild → Run workflow** only after that runner
is online.

- `rebuild_rocm = true` rebuilds the pinned ROCm 6.3.3 ARM64 core prefix, then
  builds the Armbian image.
- `rebuild_rocm = false` reuses the existing
  `$MI50_BUILDER_ROOT/ArmbianOPi5P/build/cache/mi50-arm64-cross/target-rocm`
  prefix and rebuilds only the Armbian kernel/rootfs/image.
- `armbian_ref` defaults to the Armbian framework commit used for the verified
  November 27, 2026 image. Changing it is an explicit framework update; the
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
the tier, score, and hardware limitations. The core-only image includes the
ARM64 ROCm/HIP core and MI50 kernel integration, but not PyTorch, rocBLAS,
hipBLAS, or bitsandbytes. Separate compile jobs for those projects do not
mean that those packages are installed in this image.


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
module. It also requires the latest Armbian build log to show both the MI50
GTT patch and compilation of `amdgpu_ttm.o`.

For each successful build, the image output directory contains:

- the raw `.img` image;
- a `.img.zst` compressed copy;
- SHA-256 sidecars for both;
- a `.manifest.json` with source revisions and payload/image digests.

The release contains 1800 MiB `.img.zst.part-NNN` segments plus the sidecars,
manifest, download instructions, and build log.

The builder also requires a provenance marker in the cache before a
no-ROCm-rebuild run, so an untracked or mismatched prefix is not reused
silently.

These are build-time and filesystem checks. They do not establish that the
Orange Pi 5 Plus boots successfully or that the MI50 is detected and executes
HIP workloads. Those tests determine promotion from alpha to beta and release
candidate under [RELEASE-READINESS.md](RELEASE-READINESS.md).


## Cache correctness and target-rootfs dependency audit

The builder's `rocm` and `image` modes check separate prerequisite sets.
The ROCm cross-build mode requires the host LLVM/AMDGPU toolchain, QEMU and
`mmdebstrap`; it does not require Zstandard, partition tools, loop devices,
or mount privileges. Image mode requires those tools plus native Armbian host
support and ARM64 binfmt/QEMU execution. Armbian runs directly on the host
with `PREFER_DOCKER=no`; the finished image is mounted read-only for audit.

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
