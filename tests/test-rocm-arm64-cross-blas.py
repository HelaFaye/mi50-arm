#!/usr/bin/env python3
"""Static regression checks for the experimental ARM64 rocBLAS/hipBLAS stages."""

from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/build-rocm-arm64-cross.sh"
TEXT = SCRIPT.read_text()


def function_body(name, next_name):
    start = TEXT.index(f"{name}() {{")
    end = TEXT.index(f"{next_name}() {{", start)
    return TEXT[start:end]


class CrossBlasTests(unittest.TestCase):
    def test_all_blas_stages_are_in_the_default_order_and_dispatch(self):
        match = re.search(r"^STAGES=\(([^)]*)\)$", TEXT, re.MULTILINE)
        self.assertIsNotNone(match)
        stages = match.group(1).split()
        expected = [
            "blas_fetch",
            "msgpack",
            "hipblas_common",
            "rocblas",
            "hipblas",
            "blas_verify",
            "verify",
        ]
        hip_index = stages.index("hip")
        self.assertEqual(stages[hip_index + 1:], expected)
        for stage in expected[:-1]:
            self.assertIn(f"{stage}) stage_{stage} ;;", TEXT)
        self.assertEqual(subprocess.check_output(
            ["bash", str(SCRIPT), "--list"], text=True
        ).splitlines(), stages)

    def test_upstream_release_sources_are_pinned_to_reviewed_commits(self):
        pins = {
            "ROCBLAS_COMMIT": "8ebd6c11c40b7cd785c78d8d5a032e37dc913924",
            "TENSILE_COMMIT": "aca95d1743c243dd0dd0c8b924608bc915ce1ae7",
            "HIPBLAS_COMMON_COMMIT": "c0815cfbff6aa29d2640a624db5175c36e00b046",
            "HIPBLAS_COMMIT": "e75831fa5e92638c8473bd01aea65a3df181d041",
            "MSGPACK_COMMIT": "8c602e8579c7e7d65d6f9c6703c9699db3fb0488",
        }
        for name, sha in pins.items():
            with self.subTest(name=name):
                self.assertRegex(TEXT, rf"(?m)^{name}={sha}$")

        fetch = function_body("stage_blas_fetch", "stage_msgpack")
        for name in ("rocBLAS", "Tensile", "hipBLAS-common", "hipBLAS", "msgpack-c"):
            self.assertIn(f"verify_blas_repo_pin {name}", fetch)
        for repo, directory, commit in (
            ("rocBLAS", "rocBLAS", "ROCBLAS_COMMIT"),
            ("Tensile", "Tensile", "TENSILE_COMMIT"),
            ("hipBLAS-common", "hipBLAS-common", "HIPBLAS_COMMON_COMMIT"),
            ("hipBLAS", "hipBLAS", "HIPBLAS_COMMIT"),
        ):
            self.assertIn(f'clone_rocm_repo {repo} {directory} "${commit}"', fetch)
        self.assertIn('local repo=$1 dir="$SRC/$2" expected_commit=${3:-} actual', TEXT)
        self.assertIn('git -C "$dir" rev-parse HEAD', TEXT)
        self.assertIn('git clone --depth 1 --branch "$MSGPACK_TAG"', fetch)
        self.assertIn("status --porcelain --untracked-files=all", TEXT)
        self.assertIn("source checkout is dirty", TEXT)
        self.assertIn('[ "$tensile_pin" = "$TENSILE_COMMIT" ]', fetch)


    def test_resumed_blas_consumer_stages_revalidate_source_pins(self):
        stages = (
            ("stage_msgpack", "prepare_blas_toolchain", (("msgpack-c", "MSGPACK_COMMIT"),)),
            ("stage_hipblas_common", "stage_rocblas", (("hipBLAS-common", "HIPBLAS_COMMON_COMMIT"),)),
            ("stage_rocblas", "stage_hipblas", (("rocBLAS", "ROCBLAS_COMMIT"), ("Tensile", "TENSILE_COMMIT"))),
            ("stage_hipblas", "stage_blas_verify", (("hipBLAS", "HIPBLAS_COMMIT"), ("hipBLAS-common", "HIPBLAS_COMMON_COMMIT"))),
        )
        for start, end, repositories in stages:
            body = function_body(start, end)
            for repository, commit_name in repositories:
                with self.subTest(stage=start, repository=repository):
                    self.assertIn(
                        f'verify_blas_repo_pin {repository} "${commit_name}"',
                        body,
                    )

    def test_msgpack_is_host_only_pinned_and_header_only(self):
        stage = function_body("stage_msgpack", "prepare_blas_toolchain")
        for token in (
            "MSGPACK_USE_BOOST=OFF",
            "MSGPACK_BUILD_TESTS=OFF",
            "MSGPACK_BUILD_EXAMPLES=OFF",
            "MSGPACK_BUILD_DOCS=OFF",
            'cmake --install "$BLD/msgpack-c"',
            '"$MSGPACK_PREFIX/include/msgpack.hpp"',
        ):
            self.assertIn(token, stage)

    def test_blas_toolchain_separates_host_tools_from_aarch64_target(self):
        stage = function_body("prepare_blas_toolchain", "blas_cmake_args")
        for token in (
            '[ "$CROSS_COMPILER" = clang ]',
            '--target=aarch64-linux-gnu',
            '--sysroot="$SYSROOT"',
            '--gcc-install-dir="$gcc_dir"',
            '-stdlib=libstdc++',
            'set(CMAKE_C_COMPILER "%s")',
            'set(CMAKE_CXX_COMPILER "%s")',
            'set(CMAKE_ASM_COMPILER "%s")',
            '"$wrap_dir/aarch64-hip-clang"',
            '"$wrap_dir/aarch64-hip-clang++"',
            'TENSILE_ROCM_PATH="$HOST_ROCM"',
            'TENSILE_ROCM_ASSEMBLER_PATH="$HOST_LLVM/bin/clang++"',
            'TENSILE_ROCM_OFFLOAD_BUNDLER_PATH="$HOST_LLVM/bin/clang-offload-bundler"',
            'set(CMAKE_Fortran_COMPILER "%s")',
            '"$wrap_dir/aarch64-hip-gfortran"',
            '--sysroot="$SYSROOT"',
        ):
            self.assertIn(token, stage)
        self.assertIn('export BLAS_CXX="$wrap_dir/aarch64-hip-clang++"', stage)
        self.assertIn('list(APPEND CMAKE_FIND_ROOT_PATH "%s")', stage)

    def test_preflight_and_resume_toolchain_require_aarch64_gfortran(self):
        preflight = function_body("stage_preflight", "verify_sysroot_contents")
        toolchain = function_body("prepare_blas_toolchain", "blas_cmake_args")
        self.assertIn('FORTRAN_COMPILER=${FORTRAN_COMPILER:-aarch64-linux-gnu-gfortran}', TEXT)
        self.assertIn('command -v "$FORTRAN_COMPILER"', preflight)
        self.assertIn('"$FORTRAN_COMPILER" -dumpmachine', preflight)
        self.assertIn('aarch64*)', preflight)
        # Resume mode starts at blas_fetch and bypasses preflight, so enforce
        # the target-triple check again before generating the BLAS toolchain.
        self.assertIn('command -v "$FORTRAN_COMPILER"', toolchain)
        self.assertIn('"$fortran_path" -dumpmachine', toolchain)
        self.assertIn('aarch64*)', toolchain)

    def test_blas_cmake_configuration_is_limited_to_gfx906(self):
        args = function_body("blas_cmake_args", "stage_hipblas_common")
        for token in (
            "-DROCM_PATH=",
            "-Dhip_DIR=",
            "-DHIP_PLATFORM=amd",
            "-DAMDGPU_TARGETS=gfx906",
            "-DGPU_TARGETS=gfx906",
            "-DCMAKE_INSTALL_RPATH=/opt/rocm/lib",
            "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY",
        ):
            self.assertIn(token, args)

    def test_rocblas_build_generates_gfx906_tensile_only_without_optional_lt(self):
        stage = function_body("stage_rocblas", "stage_hipblas")
        for token in (
            "BUILD_WITH_TENSILE=ON",
            "BUILD_WITH_HIPBLASLT=OFF",
            "Tensile_TEST_LOCAL_PATH",
            "Tensile_COMPILER=amdclang++",
            "Tensile_LIBRARY_FORMAT=msgpack",
            "Tensile_LOGIC=asm_full",
            "Tensile_SEPARATE_ARCHITECTURES=ON",
            "Tensile_LAZY_LIBRARY_LOADING=ON",
            "Tensile_CPU_THREADS",
            'cmake --install "$BLD/rocBLAS"',
        ):
            self.assertIn(token, stage)
        self.assertIn("verify_blas_repo_pin rocBLAS", TEXT)
        self.assertIn("verify_blas_repo_pin Tensile", TEXT)

    def test_rocblas_exposes_host_amdclang_tools_to_tensile(self):
        stage = function_body("stage_rocblas", "stage_hipblas")
        path_prefix = 'PATH="$HOST_VENV/bin:$HOST_ROCM/bin:$HOST_LLVM/bin:$PATH"'
        self.assertEqual(stage.count(path_prefix), 2)
        self.assertIn("Tensile_COMPILER=amdclang++", stage)
        self.assertIn('ln -sf "$HOST_LLVM/bin/$t" "$HOST_ROCM/bin/amd$t"', TEXT)

    def test_hipblas_build_uses_rocblas_and_disables_solver(self):
        stage = function_body("stage_hipblas", "stage_blas_verify")
        self.assertIn('"$TARGET_ROCM/lib/librocblas.so"', stage)
        self.assertIn("BUILD_WITH_SOLVER=OFF", stage)
        self.assertIn('hipblas_build="$BLD/hipBLAS-noble-fortran"', stage)
        self.assertIn('cmake -S "$SRC/hipBLAS" -B "$hipblas_build"', stage)
        self.assertIn('-DCMAKE_Fortran_COMPILER="$fortran_wrap"', stage)
        self.assertIn('cmake --build "$hipblas_build" --parallel "$JOBS"', stage)
        self.assertIn('cmake --install "$hipblas_build"', stage)

    def test_final_blas_gate_requires_aarch64_libraries_and_gfx906_kernel_inventory(self):
        stage = function_body("stage_blas_verify", "stage_verify")
        self.assertIn("for library in rocblas hipblas", stage)
        self.assertIn('"$TARGET_ROCM/lib/lib${library}.so"', stage)
        self.assertIn("Machine:.*AArch64", stage)
        self.assertIn("lib/rocblas/library", stage)
        self.assertIn("gfx906", stage)
        self.assertIn("find", stage)
        self.assertIn("readelf", stage)
        self.assertIn("gfx906_objects", stage)
        self.assertIn("AMD:AMDGPU:9:0:[67]", stage)

        checker = function_body("check_elf_tree", "prepare_hip_glibc_compat_overlay")
        self.assertIn("device_candidates", checker)
        self.assertIn("AMD GPU|AMDGPU", checker)
        self.assertIn("AArch64 host ELF or AMDGPU code object", checker)

        verify = function_body("stage_verify", "run_stage")
        self.assertIn('check_elf_tree "$TARGET_ROCM"', verify)
        self.assertIn("GLIBC': (2, 39)", TEXT)
        self.assertIn("GLIBCXX': (3, 4, 32)", TEXT)

    def test_blas_build_is_not_misrepresented_as_hardware_qualification(self):
        self.assertIn("execution remains hardware-only", TEXT)
        self.assertIn("hardware-only", TEXT)
        self.assertIn("QEMU rocminfo startup passed", TEXT)


if __name__ == "__main__":
    unittest.main(verbosity=2)
