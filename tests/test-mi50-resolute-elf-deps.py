#!/usr/bin/env python3
"""Exercise the Resolute DT_NEEDED checker with synthetic ELF dependencies."""
from __future__ import annotations

import shutil
from pathlib import Path
import subprocess
import tempfile
import runpy

ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "scripts/check-mi50-image-elf-deps.py"


def run(args: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(args, text=True, capture_output=True, check=False)
    if check and result.returncode:
        raise RuntimeError(
            f"Command failed: {args}\n{result.stdout}\n{result.stderr}"
        )
    return result


def build_shared(source: Path, output: Path, soname: str) -> None:
    run([
        "cc", "-shared", "-fPIC", "-nostdlib",
        f"-Wl,-soname,{soname}", str(source), "-o", str(output),
    ])


def main() -> None:
    if not shutil.which("cc") or not shutil.which("readelf"):
        raise SystemExit("This test requires a C compiler and readelf")

    checker = runpy.run_path(str(CHECKER))
    expand_rpaths = checker["expand_rpaths"]
    paths = expand_rpaths(
        "/opt/rocm/bin/hip-smoke",
        ["$ORIGIN/../lib", "${ORIGIN}/../lib"],
    )
    if paths != ["/opt/rocm/lib", "/opt/rocm/lib"]:
        raise AssertionError(f"Incorrect ORIGIN expansion: {paths}")

    with tempfile.TemporaryDirectory(prefix="mi50-elf-deps-") as temp:
        root = Path(temp) / "rootfs"
        rocm = root / "opt/rocm"
        rocm_bin = rocm / "bin"
        rocm_lib = rocm / "lib"
        system_lib = root / "usr/lib/aarch64-linux-gnu"
        for directory in (rocm_bin, rocm_lib, system_lib):
            directory.mkdir(parents=True)

        local_source = Path(temp) / "local.c"
        system_source = Path(temp) / "system.c"
        app_source = Path(temp) / "app.c"
        local_source.write_text("void mi50_local_probe(void) {}\n")
        system_source.write_text("void mi50_system_probe(void) {}\n")
        app_source.write_text(
            "extern void mi50_local_probe(void); "
            "extern void mi50_system_probe(void); "
            "void _start(void) { mi50_local_probe(); mi50_system_probe(); }\n"
        )

        local_real = rocm_lib / "libmi50-local.so.1.0"
        local_link = rocm_lib / "libmi50-local.so.1"
        system_real = system_lib / "libmi50-system.so.1.0"
        system_link = system_lib / "libmi50-system.so.1"
        build_shared(local_source, local_real, "libmi50-local.so.1")
        build_shared(system_source, system_real, "libmi50-system.so.1")
        local_link.symlink_to(local_real.name)
        system_link.symlink_to(system_real.name)

        app = rocm_bin / "mi50-elf-deps-probe"
        run([
            "cc", "-nostdlib", "-Wl,-e,_start", "-Wl,--no-as-needed",
            f"-L{rocm_lib}", "-Wl,-rpath,$ORIGIN/../lib",
            "-l:libmi50-local.so.1",
            f"-L{system_lib}", "-Wl,-rpath,/usr/lib/aarch64-linux-gnu",
            "-l:libmi50-system.so.1",
            str(app_source), "-o", str(app),
        ])

        passed = run(["python3", str(CHECKER), str(rocm), str(root)], check=False)
        if passed.returncode:
            raise AssertionError(
                f"Expected dependency closure to pass:\n{passed.stdout}\n{passed.stderr}"
            )
        if "DT_NEEDED closure resolved" not in passed.stdout:
            raise AssertionError(f"Missing success summary:\n{passed.stdout}")

        system_real.unlink()
        failed = run(["python3", str(CHECKER), str(rocm), str(root)], check=False)
        if failed.returncode == 0:
            raise AssertionError("Missing system SONAME unexpectedly passed")
        if "libmi50-system.so.1" not in failed.stderr:
            raise AssertionError(f"Failure did not identify the unresolved SONAME:\n{failed.stderr}")

    print("PASS: Resolute DT_NEEDED checker follows $ORIGIN and ${ORIGIN} paths plus rootfs symlinks")
    print("PASS: missing rootfs SONAME is rejected with a specific diagnostic")


if __name__ == "__main__":
    main()
