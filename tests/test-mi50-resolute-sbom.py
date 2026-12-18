#!/usr/bin/env python3
"""Fixture test for the artifact-derived Resolute SPDX package/source SBOM."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
GENERATOR = ROOT / "scripts/create-mi50-resolute-sbom.py"
IMAGE_SHA = "a" * 64
SOURCE_COMMITS = {
    "ROCM_CMAKE_COMMIT": "1" * 40,
    "LLVM_PROJECT_COMMIT": "2" * 40,
    "ROCR_RUNTIME_COMMIT": "3" * 40,
    "ROCMINFO_COMMIT": "4" * 40,
    "HIP_COMMIT": "5" * 40,
    "CLR_COMMIT": "6" * 40,
    "ROCBLAS_COMMIT": "7" * 40,
    "TENSILE_COMMIT": "8" * 40,
    "HIPBLAS_COMMON_COMMIT": "9" * 40,
    "HIPBLAS_COMMIT": "a" * 40,
    "MSGPACK_COMMIT": "b" * 40,
}

with tempfile.TemporaryDirectory(prefix="mi50-sbom-test-") as tmp:
    base = Path(tmp)
    rootfs = base / "rootfs"
    (rootfs / "etc").mkdir(parents=True)
    (rootfs / "var/lib/dpkg").mkdir(parents=True)
    (rootfs / "etc/os-release").write_text(
        'NAME="Ubuntu"\nID=ubuntu\nVERSION_ID="26.04"\nVERSION_CODENAME=resolute\n'
    )
    (rootfs / "var/lib/dpkg/status").write_text(
        "Package: base-files\nStatus: install ok installed\nVersion: 1-resolute\nArchitecture: arm64\n\n"
        "Package: linux-image-current-rockchip64\nStatus: install ok installed\n"
        "Version: 6.18.68-test\nArchitecture: arm64\nSource: linux\n\n"
        "Package: firmware-test\nStatus: deinstall ok config-files\nVersion: 1\nArchitecture: all\n\n"
    )
    manifest = base / "image.manifest.json"
    manifest.write_text(json.dumps({
        "image_sha256": IMAGE_SHA,
        "board": "orangepi5-plus",
        "distribution": "Ubuntu 26.04 Resolute",
        "rocm_source_tag": "rocm-6.3.3",
        "rocm_source_commits": SOURCE_COMMITS,
        "armbian_build_commit": "c" * 40,
        "mi50_arm_commit": "d" * 40,
        "kernel_source_ref": "commit:" + "e" * 40,
        "kernel": "6.18.68",
    }))
    output = base / "sbom.spdx.json"
    subprocess.run(
        [sys.executable, str(GENERATOR), str(rootfs), str(manifest), IMAGE_SHA, str(output)],
        check=True,
    )
    sbom = json.loads(output.read_text())
    assert sbom["spdxVersion"] == "SPDX-2.3"
    assert sbom["name"].endswith(IMAGE_SHA)
    names = {item["name"] for item in sbom["packages"]}
    assert "base-files" in names
    assert "linux-image-current-rockchip64" in names
    assert "firmware-test" not in names
    assert "rocBLAS" in names
    assert "Armbian build framework" in names
    assert "Linux kernel source" in names
    assert "mi50-arm image integration" in names
    source_versions = {
        item["name"]: item["versionInfo"]
        for item in sbom["packages"]
        if item["name"] in {"rocBLAS", "hipBLAS", "msgpack-c", "Tensile"}
    }
    assert source_versions == {
        "rocBLAS": SOURCE_COMMITS["ROCBLAS_COMMIT"],
        "hipBLAS": SOURCE_COMMITS["HIPBLAS_COMMIT"],
        "msgpack-c": SOURCE_COMMITS["MSGPACK_COMMIT"],
        "Tensile": SOURCE_COMMITS["TENSILE_COMMIT"],
    }
    assert len(sbom["relationships"]) == len(sbom["packages"])
    assert all(item["licenseDeclared"] == "NOASSERTION" for item in sbom["packages"])
    assert all(item["filesAnalyzed"] is False for item in sbom["packages"])
    assert any(
        ref["referenceLocator"] == f"pkg:deb/ubuntu/base-files@1-resolute?arch=arm64"
        for package in sbom["packages"]
        for ref in package.get("externalRefs", [])
    )
print("PASS: Resolute SPDX SBOM lists installed dpkg packages and pinned source components")
print("PASS: non-installed packages are excluded and license fields remain NOASSERTION")
