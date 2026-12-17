# Testing

This records what has been tested, how, and what still needs the real
hardware (Orange Pi 5 Plus plus an MI50). The audit ran on 2026-11-03/04 in a
4-core x86_64 Ubuntu 24.04 container with no GPU, plus Ubuntu 24.04 and
Debian trixie **arm64** chroots under qemu-user.

## Results

| Area | What was done | Result |
| --- | --- | --- |
| Shell scripts | `shellcheck` on every script, the tests and the Armbian extension | clean |
| `check-mi50.sh` | `tests/test-check-mi50.sh`: 12 simulated systems, including KFD errors, a cross-agent gfx906 false-positive and a successful probe with no gfx906 GPU agent; fake sysfs/devicetree, `lspci`, `dmesg` and `rocminfo` | 12/12 systems plus non-coherent-memory and physical-gfx-identity environment assertions on x86; the earlier first 6/6 cross-architecture results remain, new cases not yet rerun under ARM64 QEMU |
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


## Distinguish native ROCm build from experimental cross-BLAS stages — 2026-12-13

The full native ARM64 `scripts/build-rocm-aarch64.sh` result in the table above
is not evidence for the separate cross-build branch
`feat/cross-rocblas-hipblas`. Its remote head `9f914dc40cf9bde2c99e839d32997ca0289c796c`
adds `blas_fetch`, `msgpack`, `hipblas_common`, `rocblas` and `hipblas`,
but the successful generic CI [48246799072](https://github.com/HelaFaye/mi50-arm/actions/runs/48246799072)
and gfx906 compile run [48246799064](https://github.com/HelaFaye/mi50-arm/actions/runs/48246799064)
did not execute those stages. The branch adds no BLAS-specific tests. No
completed cross-BLAS build, AArch64 rocBLAS/hipBLAS ELF pair, gfx906 Tensile
kernel inventory, or Resolute dependency-closure report is established.

Keep the branch experimental and separate from production until the real
cross-build stages, library architecture/kernel checks, and Resolute ABI
audit pass. See [ROCm build boundaries](docs/ROCM.md#deferred-rocblashipblas-cross-build-extension).



## 2026-12-13 — port pinned rocBLAS/hipBLAS cross-build stages

The stale `feat/cross-rocblas-hipblas` branch was not merged: it was 5 commits
ahead and 41 behind the current production `main`. Its five stage additions
were ported onto a separate branch created from MI50 `main` at
`6ed2dbdbda47881e738deb297fdfb44a66a46d2f`:

- Branch: `work/rocblas-hipblas-cross-validation`.
- Initial implementation commit: `a0ff1850c2470055bf8903afaccd9b9b03045d8f`.
- Regression test: `tests/test-rocm-arm64-cross-blas.py`.
- CI: the new test is added to the existing ROCm ARM64 cross-build regression
  step; the existing workflow is reused rather than duplicated.
- Source pins: rocBLAS `8ebd6c11c40b7cd785c78d8d5a032e37dc913924`,
  Tensile `aca95d1743c243dd0dd0c8b924608bc915ce1ae7`,
  hipBLAS-common `c0815cfbff6aa29d2640a624db5175c36e00b046`,
  hipBLAS `e75831fa5e92638c8473bd01aea65a3df181d041`, and msgpack-c
  `8c602e8579c7e7d65d6f9c6703c9699db3fb0488`.

The `blas_verify` stage now requires AArch64 `librocblas.so` and
`libhipblas.so`, plus a gfx906-named Tensile library entry. The subsequent
existing `verify` stage audits recursive ELF dependencies and Noble symbol
version ceilings.

**Not yet run:** the static suite and CI for this branch, the full cross-BLAS
build, output ELF/ABI audit against the Resolute 26.04 rootfs, or physical
MI50 hardware validation. Do not merge or use this branch as an image source
until those gates have been completed. The user's existing local worktree,
uncommitted MI50 patch, and build directories were not modified by the remote
branch operations.



The final prefix audit classifies ELF64 AArch64 host objects separately from
AMDGPU code objects. The latter are excluded from the host `DT_NEEDED` walk;
the BLAS gate separately requires a gfx906 Tensile manifest and at least one
AMDGPU ELF code object identified by its filename or ISA note. LLVM's AMDGPU
ISA note mapping identifies `AMD:AMDGPU:9:0:6` and `9:0:7` as gfx906
variants. This prevents valid GPU kernels from being mistaken for
non-AArch64 host libraries while retaining strict host-library ABI checks.


The standard CI also executes the real pinned BLAS `blas_fetch` and
`msgpack` stages on a clean hosted x86-64 runner. This verifies all five
source checkouts and installs the header-only msgpack dependency without
requiring the target sysroot or GPU. It does **not** run the rocBLAS/Tensile
or hipBLAS cross-build; those still require the persistent external builder.

## 2026-12-13 — hipBLAS cross-Fortran configure requirement

Upstream ROCm 6.3.3 hipBLAS CMake declares `project(... LANGUAGES CXX
Fortran)` even when `BUILD_WITH_SOLVER=OFF`. The cross-BLAS path now checks
for an AArch64 GNU Fortran compiler (default
`aarch64-linux-gnu-gfortran`; override with `FORTRAN_COMPILER`), verifies
its target triple, writes a sysroot-aware compiler wrapper into the isolated
build directory, and sets
`CMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY` for BLAS CMake configure
probes.

This was added after source inspection of the pinned upstream hipBLAS
`rocm-6.3.3` CMakeLists. It is not evidence that the Fortran compiler is
available on the user's host or that the full BLAS build has succeeded.
