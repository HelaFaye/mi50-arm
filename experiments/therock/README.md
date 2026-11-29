
# TheRock ARM64 / gfx906 experiment

**Status:** isolated research/build track; not a production migration.

The existing ROCm 6.3.3 build, image integration, and image-rebuild workflow
remain the production baseline. This experiment must not modify or replace
those paths until the migration gates below pass.

## Pinned upstream

The source revision is fixed in [lock.json](lock.json):

- Upstream: [ROCm/TheRock](https://github.com/ROCm/TheRock)
- Commit: [b5dc19e3c7ac260a5f179ac2b68b87951ec5bf14](https://github.com/ROCm/TheRock/commit/b5dc19e3c7ac260a5f179ac2b68b87951ec5bf14)
- Upstream version: 10.3.0
- GPU target: gfx906 (MI50)

The pin is deliberate. Do not silently advance this experiment to upstream
main. Update the lock only after reviewing GPU exclusions, source topology,
toolchain changes, and compatibility with the target Ubuntu release.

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
|---|---|---|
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

Use a dedicated native AArch64 Linux builder with a separate persistent
workspace (at least 240 GB free). The initial build should use TheRock's
documented Ubuntu 24.04 environment and pinned source revision, with the
minimal feature selection above.

Use `build_tools/fetch_sources.py` and the `compiler-runtime` stage as the
starting source-set boundary, then verify the resolved enabled-feature report
before building. The stage includes more groups than our intended allowlist;
the CMake feature report and produced artifact manifest must prove that
unwanted components stayed disabled.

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
hardware tests. Compare failure modes and performance before considering a
default-stack change.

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
