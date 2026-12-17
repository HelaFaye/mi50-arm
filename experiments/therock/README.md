# TheRock ARM64 / gfx906 experiment

**Status:** isolated research/build track; not a production migration.

The existing ROCm 6.3.3 build, image integration, and image-rebuild workflow
remain the production baseline. This experiment must not modify or replace
those paths until the migration gates below pass.

For the history and credits of the separate ROCm ARM64 patches (native-kernel
coherency patch and x86_64-to-AArch64 cross-build patch series), see the
project-wide [patch provenance ledger](../../docs/PATCH-PROVENANCE.md).

## Pinned upstream

The source revision is fixed in [lock.json](lock.json):

- Upstream: [ROCm/TheRock](https://github.com/ROCm/TheRock)
- Commit: [b5dc19e3c7ac260a5f179ac2b68b87951ec5bf14](https://github.com/ROCm/TheRock/commit/b5dc19e3c7ac260a5f179ac2b68b87951ec5bf14)
- Upstream version: 10.3.0
- GPU target: gfx906 (MI50)

The pin is deliberate. Do not silently advance this experiment to upstream
main. Update the lock only after reviewing GPU exclusions, source topology,
toolchain changes, and compatibility with the target Ubuntu release.

## Relationship to TheRock: code provenance and project scope

This repository is **not** a forked or reimplemented ROCm/TheRock tree. The
actual compiler, HIP runtime, ROCR runtime, KPack, and their upstream
dependencies are fetched from the pinned TheRock checkout and its pinned
submodules when the native build runs.

Our added files provide target-specific integration and validation:

| Our file | Project-authored responsibility |
| --- | --- |
| `experiments/therock/lock.json` | Immutable upstream commit/version/GPU pin |
| `experiments/therock/audit.py` | Checks upstream support metadata, gfx906 exclusions, CI policy, ARM64 handling, and artifact dependencies |
| `scripts/build-therock-arm64-gfx906.sh` | Native ARM64 build orchestration, storage/OS/tool checks, feature allowlist enforcement, output checks, and provenance capture |
| `.github/workflows/therock-arm64-gfx906-audit.yml` | CI source-metadata audit |
| `.github/workflows/therock-arm64-gfx906-build.yml` | Manual source-validation and dedicated native ARM64 build workflow |
| `experiments/therock/README.md` | Research, scope, prerequisites, and validation/migration criteria |

The build script deliberately calls TheRock's own
`build_tools/fetch_sources.py` and
`build_tools/generate_therock_manifest.py`, configures TheRock's published
CMake feature options, and builds its `therock-artifacts` and `therock-dist`
targets. Those tools and targets remain upstream code; we do not vendor copies
of their implementation into this repository.

At the experiment branch snapshot `1c31f4a0096e155f435437070d72c42309f03ede`,
the branch adds six files and 903 lines: 302 lines of audit code, 281 lines
of build orchestration, 107 lines of workflows, 207 lines of documentation,
and a six-line source lock. Those additions are our integration layer; they
are not a replacement implementation of ROCm or TheRock.

The appropriate project description is **an ARM64/gfx906 TheRock integration,
build, and validation experiment**. We should not describe it as an independent
ROCm implementation or claim upstream implementation ownership.

## Historical context: ROCm 6.3.x and TheRock

We checked the public TheRock commit and release history as of 2026-11-29.
That history does not establish a formal TheRock 6.3.3 release or a validated
TheRock-built ROCm 6.3.3 stack for gfx906/MI50.

Relevant milestones:

1. **18 January 2025 — ROCm 6.3.1.** TheRock commit
   [`96c0e49`](https://github.com/ROCm/TheRock/commit/96c0e49b689ece6ec0a320c0c1d4385006e0048e),
   titled “Bump to rocm 6.3.1”, changed the top-level version from 6.1.0 to
   6.3.1. Its explicit `AMDGPU_TARGETS` list was
   `gfx90a gfx940 gfx942 gfx1100`—it did not include gfx906. The commit notes
   also describe moving LLVM under `lib/llvm`, a new rocprofiler dependency
   for `libamdhip64`, RCCL compiler/dependency changes, removal of 6.1
   patches, and moving ROCR to the top level.

2. **3 March 2025 — source pinning model changed.** Commit
   [`0a102e4`](https://github.com/ROCm/TheRock/commit/0a102e4e3237e676fa84e8475075f9f51947a032)
   replaced the `repo` manifest-based source layout with Git submodules. Its
   rationale explicitly favors hermetic, committed source pins over floating
   manifest heads. It does not document a 6.3.3 build or MI50 validation.

3. **2 April 2025 — explicit 6.4.0 version file.** Commit
   [`4bf64ec`](https://github.com/ROCm/TheRock/commit/4bf64ec2301536274034e9b94bba773734019e01)
   introduced `version.json` with `rocm-version: 6.4.0`.

4. **11 June 2025 — move to 7.0.0.** Commit
   [`ce80990`](https://github.com/ROCm/TheRock/commit/ce80990fd311a7bb40b4454965bd600f81ac5859)
   changed the recorded version from 6.5.0 to 7.0.0.

The public TheRock GitHub releases we reviewed start with
[`therock-7.10`](https://github.com/ROCm/TheRock/releases/tag/therock-7.10)
on 11 December 2025. We found no public TheRock 6.3.3 release tag or release
notes. This does not rule out an individual developer having run an
unpublished or local 6.3.3 build; it means we have no public upstream evidence
to treat one as an official or validated baseline.

### What the official ROCm 6.3.3 documentation says

AMD published ROCm 6.3.3 on 19 February 2025. Its release notes say OS and
hardware support were unchanged from 6.3.2. The versioned
[ROCm 6.3.3 Linux installation guide](https://rocm.docs.amd.com/_/downloads/install-on-linux/en/docs-6.3.3/pdf/)
§9.1 explicitly lists **AMD Instinct MI50 — GCN5.1 — gfx906** in its
supported-GPU table. This is GPU-level support for 6.3.3; it is not
qualification of our AArch64 RK3588 host platform.

There is a documentation mismatch: the condensed
[6.3.3 compatibility matrix](https://rocm.docs.amd.com/en/docs-6.3.3/compatibility/compatibility-matrix.html)
GPU/LLVM target list omits gfx906, while the detailed Linux installation guide
lists MI50/gfx906. Record both, and use the detailed versioned GPU support
table when answering whether the MI50 itself is listed.

AMD's 6.3.3 Linux guide §10.5 also documents a multi-GPU hang where utilization
stays at 100% without an expected temperature rise. It recommends checking
for `iommu=pt` and references
[RCCL issue #1129](https://github.com/ROCm/rccl/issues/1129). This resembles
the symptom in TheRock issue #9141 below, but does not prove both reports
share a cause.

- [ROCm 6.3.3 release notes](https://rocm.docs.amd.com/en/docs-6.3.3/about/release-notes.html)
- [ROCm 6.3.3 Linux installation guide (PDF)](https://rocm.docs.amd.com/_/downloads/install-on-linux/en/docs-6.3.3/pdf/)
- [ROCm 6.3.3 compatibility matrix](https://rocm.docs.amd.com/en/docs-6.3.3/compatibility/compatibility-matrix.html)

### Relevant user reports (not upstream validation)

- [TheRock issue #9141](https://github.com/ROCm/TheRock/issues/9141), opened
  27 July 2025, describes a four-MI50 system running ROCm 6.3.3. The reporter
  observed 100% GPU utilization after loading multiple models with
  `device_map="auto"`. It is a user-submitted troubleshooting report; it does
  not identify the ROCm build as TheRock-produced or establish general support.
- [TheRock issue #1264](https://github.com/ROCm/TheRock/issues/1264), opened
  17 August 2025, is about a gfx1103 Radeon 780M, not gfx906. Its author says
  ROCm 6.3.1 passed a large rocBLAS test, 6.3.3 and 6.4.1 failed, and a 7.0
  release-candidate build using TheRock also failed. It is not evidence that
  TheRock itself built or validated the 6.3.3 stack.

**Conclusion:** TheRock's published history includes a 6.3.1-era build-system
baseline, but we found no documented 6.3.3 TheRock release, gfx906 target in
that early 6.3.1 target list, or historical MI50 validation. Our existing
ROCm 6.3.3 stack and the new TheRock 10.3.0 experiment are separate projects
with different source/build histories. Do not conflate them.

## What the upstream source establishes

At the pinned revision:

1. TheRock declares gfx906 as "Radeon VII / MI50 CDNA" in
   `cmake/therock_amdgpu_targets.cmake`.
2. `SUPPORTED_GPUS.md` marks gfx906 as build-passing, but does not mark it
   sanity-tested or release-ready.
3. `build_tools/github_actions/amdgpu_family_matrix.py` schedules gfx906
   builds only on nightly triggers. Its Linux entry has no GPU test runner,
   an empty test-trigger list, and `sanity_check_only_for_family = true`.
4. The gfx906 target explicitly excludes:
   - `hipBLASLt`
   - `hipSPARSELt`
   - `composable_kernel`
   - `rocWMMA`
   - `hipTensor`
   - `rocprofiler-compute`
5. The CMake feature system recognizes `aarch64` / `arm64` as an ARM64
   processor. The build topology defines the core compiler/runtime artifacts
   as target-neutral artifacts with architecture-specific host builds.

These facts establish that gfx906 device-code generation and ARM64 host
configuration exist in the source tree. They do **not** establish that the
complete ROCm 10.3 stack runs correctly on an MI50 hosted by an Orange Pi.

The current source review did not find an upstream-documented, validated
x86_64-to-AArch64 cross-compilation recipe for the complete TheRock superbuild.
CMake's generated per-subproject toolchain support is not, by itself, proof
that LLVM bootstrap tools and every external project cross-compile correctly.
The first build experiment should therefore be a native AArch64 build. A
cross-build using our existing AMDGPU-capable x86_64 toolchain is a separate
follow-up experiment, not an assumed capability.

The automated source audit in `audit.py` enforces the pinned facts above.
It is intentionally metadata-only and does not claim runtime support.

## Minimal component scope

Start with only the host compiler and the HIP runtime chain:

| Artifact | Purpose | Upstream dependency path |
| --- | --- | --- |
| `amd-llvm` | ARM64-hosted AMD compiler toolchain with gfx906 device support | `sysdeps` |
| `core-runtime` | ROCR runtime and `rocminfo` | `base`, `sysdeps`, `amd-llvm` |
| `core-kpack` | Runtime device-code packaging support | `sysdeps` |
| `core-hip` | HIP runtime / CLR | `core-runtime`, `amd-llvm`, `core-kpack` |

All four are declared `target-neutral` in the pinned topology. That describes
their host artifact shape; the compiler must still generate gfx906 device code.

Initial CMake feature selection should be restricted to:

- `THEROCK_ENABLE_ALL=OFF`
- `THEROCK_ENABLE_CORE=OFF`
- `THEROCK_ENABLE_COMPILER=ON`
- `THEROCK_ENABLE_CORE_RUNTIME=ON`
- `THEROCK_ENABLE_KPACK=ON`
- `THEROCK_ENABLE_HIP_RUNTIME=ON`
- `THEROCK_AMDGPU_TARGETS=gfx906`
- `THEROCK_BUILD_TESTING=OFF` for the first packaging/build pass

Leave BLAS, MIOpen, composable-kernel, profiler, OpenCL, RCCL, and other optional
libraries disabled initially. Reintroduce components only after checking their
gfx906 exclusions and target build dependencies. In particular, do not treat
the presence of a library in the project as evidence that it can be built for
gfx906.

TheRock's documented full source build calls for roughly 200 GB of free disk
space and multiple hours. A dedicated experiment workspace should have at
least 240 GB free, with build logs and source caches kept separate from the
current image builder's 120 GiB workspace. This experiment must never compete
with or delete the current image build's ROCm prefix.

## Build sequence

### Phase A — pinned-source audit

Run the source-audit workflow:

**Actions → TheRock ARM64 gfx906 source audit**

It checks the immutable upstream revision, gfx906 target declaration and
exclusions, GPU readiness state, CI test coverage, ARM64 processor handling,
and the core artifact dependency chain. It does not clone submodules or build
ROCm.

### Phase B — native ARM64 core build

The manual workflow is **Actions → TheRock ARM64 gfx906 native core build**.
It has two jobs:

1. Source validation on a standard Ubuntu 24.04 runner.
2. The native build on one dedicated self-hosted runner labelled
   `self-hosted`, `linux`, `arm64`, and `therock-arm64-builder`.

The build runner must be AArch64 Ubuntu 24.04, have at least 240 GiB free on a
dedicated persistent filesystem, and provide GCC/G++, GFortran, CMake, Ninja,
Python 3.11+, pkg-config, Git, and the utilities checked by the build script.
The runner must also have TheRock's pinned patched `patchelf`; upstream
documents installing it from the checked-out TheRock source with:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  gfortran git ninja-build cmake g++ pkg-config xxd automake libtool \
  python3-venv python3-dev libegl1-mesa-dev texinfo bison flex curl make
sudo env INSTALL_PREFIX=/usr/local \
  ./dockerfiles/install_pinned_patchelf.sh
```

Mount a dedicated persistent filesystem at `/mnt/therock-mi50-arm64` and
grant ownership to the runner account. The script rejects the system root
filesystem and less than 240 GiB free space. To use a different mount path,
set the repository Actions variable `THEROCK_BUILDER_ROOT` to its absolute
path. This storage is separate from the x86-64 MI50 image builder; do not
reuse or mount the production ROCm 6.3.3 prefix here.

The workflow pins TheRock to the SHA in `lock.json`, fetches the
`compiler-runtime` source stage without optional DVC payloads, configures
only the compiler, ROCR runtime, KPack, and HIP runtime features for gfx906,
then checks the resolved CMake cache to ensure all optional groups and
components remain disabled before compilation. It builds the TheRock artifacts
and flattened distribution only when that allowlist matches exactly. The
script records its CMake cache, verified feature-selection JSON, build/configure
logs, submodule pins, source manifest, and output provenance report.

The build output remains on the dedicated ARM64 runner under
`$THEROCK_BUILDER_ROOT/output/`. Only the compact report directory is uploaded
as an Actions artifact for 30 days. This first stage proves a native ARM64
build and checks the host executables' ELF architecture; it does not prove
the resulting stack can run on the MI50.

Do not deploy these outputs into the production image yet. Preserve the full
artifact directory, TheRock manifest, configure log, and build log.

### Phase C — deployment compatibility

Before packaging the experimental outputs into the Resolute image:

- Check every host executable and shared object is AArch64.
- Inspect ELF interpreters, `DT_NEEDED`, symbol versions, and RPATH/RUNPATH.
- Compare runtime requirements against Ubuntu 26.04 Resolute.
- Verify all library and executable symlinks stay inside the experimental
  prefix.
- Confirm the TheRock package layout and device-code payload include gfx906.
- Verify no file collides with the production `/opt/rocm` tree unless the
  image integration explicitly stages the experimental prefix separately.

The existing image's Ubuntu 26.04 rootfs differs from TheRock's documented
Ubuntu 24.04 build environment. ABI and dependency compatibility must be
checked, not assumed.

### Phase D — MI50 hardware validation

On the actual Orange Pi 5 Plus + MI50 system, compare the experimental stack
against the production 6.3.3 baseline:

1. Kernel driver binds to the MI50 and exposes the expected DRM/KFD nodes.
2. `rocminfo` enumerates the MI50 as gfx906.
3. `hipcc` compiles a minimal HIP program targeting gfx906.
4. The GPU executes a kernel and returns correct results.
5. Host-to-device and device-to-host transfers pass.
6. VRAM and GTT allocations work under realistic pressure.
7. Existing gfx906 workload smoke tests and performance baselines pass.

A successful compile or filesystem audit is not a substitute for these
hardware tests. Compare failure modes and performance before considering
a default-stack change.

## Migration gates

The experimental stack may replace the current stack only after all of these
are true:

- Native ARM64 core build is reproducible from the pinned source.
- Runtime dependencies are compatible with Resolute.
- MI50 enumeration, HIP compilation, kernel execution, transfers, and memory
  tests pass on hardware.
- Required workloads have equivalent or better functionality and acceptable
  performance.
- Packaging, rollback, and provenance are tested.
- The production image can select either stack without mixing their files.

Until then, production scripts and image overlays continue to use ROCm 6.3.3.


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
