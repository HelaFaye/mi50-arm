#!/usr/bin/env python3
"""Static regression checks for the rocBLAS/hipBLAS stages of the ARM64 ROCm cross-build.

These pin the stage order, source pins, gfx906/Tensile configuration and the
installed-library checks. They do not build anything; a real cross-build run is
still the evidence that the stages complete (see docs/ROCM.md).
"""
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "scripts/build-rocm-arm64-cross.sh").read_text()
CI_BUILD = (ROOT / "scripts/ci-build-mi50-resolute-image.sh").read_text()

stages_line = re.search(r"^STAGES=\(([^)]*)\)", SCRIPT, re.M)
STAGES = stages_line.group(1).split() if stages_line else []
BLAS = ["blas_fetch", "msgpack", "hipblas_common", "rocblas", "hipblas"]


def function_body(name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{\n(.*?)^\}}", SCRIPT, re.M | re.S)
    return match.group(1) if match else ""


ROCBLAS = function_body("stage_rocblas")
HIPBLAS = function_body("stage_hipblas")
FETCH = function_body("stage_blas_fetch")
MSGPACK = function_body("stage_msgpack")
CLONE = function_body("clone_rocm_repo")
VERIFY_PIN = function_body("verify_blas_repo_pin")
HIPBLAS_COMMON = function_body("stage_hipblas_common")

checks = {
    "BLAS stages run in dependency order after hip and before verify": (
        all(stage in STAGES for stage in BLAS + ["hip", "verify"])
        and [STAGES.index(stage) for stage in ["hip", *BLAS, "verify"]]
        == sorted(STAGES.index(stage) for stage in ["hip", *BLAS, "verify"])
        and STAGES[-1] == "verify"
    ),
    "every BLAS stage has a dispatcher case": all(f"    {stage}) stage_{stage} ;;" in SCRIPT for stage in BLAS),
    "ROCm BLAS sources are cloned at the pinned ROCm tag": all(
        f"clone_rocm_repo {repo} {repo}" in FETCH for repo in ("rocBLAS", "Tensile", "hipBLAS-common", "hipBLAS")
    ),
    "the pinned tag must be among HEAD's tags, not just the described one": (
        'grep -Fxq "$TAG" < <(git -C "$dir" tag --points-at HEAD 2>/dev/null)' in CLONE
        and "--branch \"$TAG\"" in CLONE
    ),
    "all upstream BLAS repositories are locked to reviewed immutable commits": (
        all(
            re.search(rf"(?m)^{name}={sha}$", SCRIPT)
            for name, sha in {
                "ROCBLAS_COMMIT": "8ebd6c11c40b7cd785c78d8d5a032e37dc913924",
                "TENSILE_COMMIT": "aca95d1743c243dd0dd0c8b924608bc915ce1ae7",
                "HIPBLAS_COMMON_COMMIT": "c0815cfbff6aa29d2640a624db5175c36e00b046",
                "HIPBLAS_COMMIT": "e75831fa5e92638c8473bd01aea65a3df181d041",
            }.items()
        )
    ),
    "BLAS source pins reject tracked modifications and untracked files": (
        'git -C "$SRC/$name" status --porcelain --untracked-files=all' in VERIFY_PIN
        and "source checkout is dirty" in VERIFY_PIN
        and 'git -C "$dir" status --porcelain --untracked-files=all' in CLONE
        and "expected_commit" in CLONE
    ),
    "each source-consuming BLAS stage rechecks its immutable clean checkout": (
        'verify_blas_repo_pin msgpack-c "$MSGPACK_COMMIT"' in MSGPACK
        and 'verify_blas_repo_pin hipBLAS-common "$HIPBLAS_COMMON_COMMIT"' in HIPBLAS_COMMON
        and 'verify_blas_repo_pin rocBLAS "$ROCBLAS_COMMIT"' in ROCBLAS
        and 'verify_blas_repo_pin Tensile "$TENSILE_COMMIT"' in ROCBLAS
        and 'verify_blas_repo_pin hipBLAS "$HIPBLAS_COMMIT"' in HIPBLAS
    ),
    "Tensile HEAD must equal the commit rocBLAS pins in tensile_tag.txt": (
        'tensile_tag.txt' in FETCH and '[ "$tensile_pin" = "$TENSILE_COMMIT" ] || die' in FETCH
    ),
    "msgpack-c is pinned by tag and verified commit": (
        "MSGPACK_TAG=cpp-6.1.0" in SCRIPT
        and "MSGPACK_COMMIT=8c602e8579c7e7d65d6f9c6703c9699db3fb0488" in SCRIPT
        and '--branch "$MSGPACK_TAG"' in FETCH
        and "MSGPACK_COMMIT" in FETCH
    ),
    "msgpack is built without Boost and rocBLAS compiles with MSGPACK_NO_BOOST": (
        "-DMSGPACK_USE_BOOST=OFF" in MSGPACK and '-DCMAKE_CXX_FLAGS="-DMSGPACK_NO_BOOST"' in ROCBLAS
    ),
    "BLAS targets only gfx906": "-DAMDGPU_TARGETS=gfx906" in SCRIPT and "-DGPU_TARGETS=gfx906" in SCRIPT,
    "rocBLAS builds full Tensile assembly kernels without hipBLASLt": (
        "-DBUILD_WITH_TENSILE=ON -DBUILD_WITH_HIPBLASLT=OFF" in ROCBLAS
        and "-DTensile_LOGIC=asm_full" in ROCBLAS
        and "-DTensile_TEST_LOCAL_PATH=" in ROCBLAS
    ),
    "rocBLAS install is checked for AArch64 and gfx906 Tensile kernels": (
        """grep -q 'Machine:.*AArch64' < <(readelf -h "$TARGET_ROCM/lib/librocblas.so")""" in ROCBLAS
        and "-name '*gfx906*'" in ROCBLAS
        and "rocBLAS installed no gfx906 Tensile kernels" in ROCBLAS
    ),
    "hipBLAS requires a cross gfortran and only compile-checks it": (
        "command -v aarch64-linux-gnu-gfortran" in HIPBLAS
        and "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY" in HIPBLAS
    ),
    "hipBLAS builds only the installed hipblas target, without solver or clients": (
        '--target hipblas' in HIPBLAS
        and "-DBUILD_WITH_SOLVER=OFF" in HIPBLAS
        and "-DBUILD_CLIENTS_TESTS=OFF" in HIPBLAS
    ),
    "hipBLAS install is checked for AArch64": (
        """grep -q 'Machine:.*AArch64' < <(readelf -h "$TARGET_ROCM/lib/libhipblas.so")""" in HIPBLAS
    ),
    "preflight fails early when the hipblas stage's cross gfortran is missing": (
        "command -v aarch64-linux-gnu-gfortran" in function_body("stage_preflight")
    ),
    "hipBLAS refuses to start before rocBLAS is installed": '[ -e "$TARGET_ROCM/lib/librocblas.so" ] || die' in HIPBLAS,
    "rocm mode requires both AArch64 BLAS libraries and gfx906 kernels": (
        "for rel in lib/librocblas.so lib/libhipblas.so; do" in CI_BUILD
        and "Cross-build library is not AArch64" in CI_BUILD
        and 'compgen -G "$WORK_ROOT/target-rocm/lib/rocblas/library/*gfx906*"' in CI_BUILD
    ),
    "ELF audit sets aside only gfx906 AMDGPU code objects and still checks host ELF": (
        "EM_AMDGPU, ELFOSABI_AMDGPU_HSA, EF_AMDGPU_MACH_GFX906 = 224, 64, 0x02f" in function_body("check_elf_tree")
        and "expected gfx906 (0x02f)" in function_body("check_elf_tree")
        and "raise RuntimeError(f'{path}: expected ELF64 AArch64')" in function_body("check_elf_tree")
    ),
    "the final verify stage still audits the whole target prefix ELF tree": (
        'check_elf_tree "$TARGET_ROCM"' in function_body("stage_verify")
    ),
}

failed = []
for label, passed in checks.items():
    print(f"[{'PASS' if passed else 'FAIL'}] {label}")
    if not passed:
        failed.append(label)
if failed:
    raise SystemExit("Failed checks: " + "; ".join(failed))
