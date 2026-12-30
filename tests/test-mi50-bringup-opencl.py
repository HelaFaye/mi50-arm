#!/usr/bin/env python3
"""OpenCL through Mesa Rusticl in the headless bring-up image.

Checks the collector's OpenCL check against stand-in clinfo results, and that
the customizer, shell profile and image verifier agree on the packages, the
Rusticl ICD and RUSTICL_ENABLE=radeonsi. Nothing here runs clinfo or needs a GPU.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("collect", ROOT / "scripts/mi50-bringup-collect.py")
collect = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(collect)

GPU = {"vendor": "0x1002", "device": "0x66a1", "bdf": "0000:01:00.0"}
RUSTICL_LIST = (
    "Platform #0: rusticl\n"
    " `-- Device #0: AMD Instinct MI50 (radeonsi, vega20, LLVM 22.1.2, DRM 3.64, 6.18.70)\n"
)


def result(stdout: str = "", available: bool = True) -> dict:
    return {"available": available, "returncode": 0 if available else 127, "stdout": stdout, "stderr": ""}


CUSTOMIZER = (ROOT / "armbian/image/overlay/mi50-bringup-customize-image-resolute.sh").read_text()
PROFILE = (ROOT / "armbian/image/overlay/mi50-bringup.sh").read_text()
VERIFIER = (ROOT / "scripts/verify-mi50-bringup-image.sh").read_text()
COLLECTOR = (ROOT / "scripts/mi50-bringup-collect.py").read_text()

CHECKS = {
    "a listed radeonsi device passes": lambda: collect.opencl_check(result(RUSTICL_LIST), GPU)
    == {"status": "PASS", "message": "OpenCL (Rusticl) lists the MI50: `-- Device #0: AMD Instinct MI50 "
        "(radeonsi, vega20, LLVM 22.1.2, DRM 3.64, 6.18.70)"},
    "no radeonsi device with a GPU present warns, never fails": lambda: collect.opencl_check(
        result("Platform #0: rusticl\n"), GPU)["status"] == "WARN",
    "missing clinfo warns": lambda: collect.opencl_check(result(available=False), GPU)["status"] == "WARN",
    "no GPU on the bus adds no OpenCL check": lambda: collect.opencl_check(result(""), None) is None,
    "the Mali GPU alone is not taken for the MI50": lambda: collect.opencl_check(
        result("Platform #0: rusticl\n `-- Device #0: Mali-G610 (panfrost)\n"), GPU)["status"] == "WARN",
    "collector runs clinfo with RUSTICL_ENABLE=radeonsi": lambda: collect.OPENCL_ENV == {"RUSTICL_ENABLE": "radeonsi"}
    and '"17-opencl.txt": command(["clinfo", "--list"], timeout=60, env_overrides=OPENCL_ENV)' in COLLECTOR,
    "customizer installs the OpenCL loader, Rusticl and clinfo": lambda: all(
        pkg in CUSTOMIZER for pkg in ("ocl-icd-libopencl1", "mesa-opencl-icd", "clinfo")),
    "customizer fails without the Rusticl ICD": lambda: "[ -s /etc/OpenCL/vendors/rusticl.icd ] || fail" in CUSTOMIZER,
    "profile enables radeonsi only": lambda: "export RUSTICL_ENABLE=radeonsi\n" in PROFILE,
    "verifier requires clinfo, the ICD and the profile setting": lambda: all(
        text in VERIFIER for text in ("usr/bin/clinfo", "etc/OpenCL/vendors/rusticl.icd",
                                      "grep -Fqx 'export RUSTICL_ENABLE=radeonsi'")),
}

failed = [name for name, check in CHECKS.items() if not check()]
for name in CHECKS:
    print(f"{'FAIL' if name in failed else 'PASS'}: {name}")
print(f"{len(CHECKS) - len(failed)}/{len(CHECKS)} passed")
sys.exit(1 if failed else 0)
