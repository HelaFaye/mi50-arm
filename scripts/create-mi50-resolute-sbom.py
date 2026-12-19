#!/usr/bin/env python3
"""Generate an artifact-bound SPDX 2.3 package/source SBOM for a Resolute image.

Debian package inventory comes from the target image's dpkg status database.
ROCm, Linux, Armbian and project source inputs are added from the image manifest.
License conclusions remain NOASSERTION; the paired notice bundle preserves the
actual upstream/package license and copyright texts for review.
"""
from __future__ import annotations

from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sys
from urllib.parse import quote

SOURCE_COMPONENTS = {
    "ROCM_CMAKE_COMMIT": ("rocm-cmake", "ROCm/rocm-cmake"),
    "LLVM_PROJECT_COMMIT": ("llvm-project", "ROCm/llvm-project"),
    "ROCR_RUNTIME_COMMIT": ("ROCR-Runtime", "ROCm/ROCR-Runtime"),
    "ROCMINFO_COMMIT": ("rocminfo", "ROCm/rocminfo"),
    "HIP_COMMIT": ("HIP", "ROCm/HIP"),
    "CLR_COMMIT": ("CLR", "ROCm/clr"),
    "ROCBLAS_COMMIT": ("rocBLAS", "ROCm/rocBLAS"),
    "TENSILE_COMMIT": ("Tensile", "ROCm/Tensile"),
    "HIPBLAS_COMMON_COMMIT": ("hipBLAS-common", "ROCm/hipBLAS-common"),
    "HIPBLAS_COMMIT": ("hipBLAS", "ROCm/hipBLAS"),
    "MSGPACK_COMMIT": ("msgpack-c", "msgpack/msgpack-c"),
}


def parse_control(path: Path):
    fields: dict[str, str] = {}
    current: str | None = None
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not raw:
            if fields:
                yield fields
            fields = {}
            current = None
        elif raw[0] in " \t":
            if current is not None:
                fields[current] += "\n" + raw[1:]
        elif ":" in raw:
            key, value = raw.split(":", 1)
            current = key
            fields[key] = value.lstrip()
    if fields:
        yield fields


def purl(name: str, version: str, arch: str | None = None) -> str:
    result = f"pkg:deb/ubuntu/{quote(name, safe='.+-_')}@{quote(version, safe='.+-_:~')}"
    if arch:
        result += f"?arch={quote(arch, safe='.+-_')}"
    return result


def package_record(
    spdx_id: str,
    name: str,
    version: str,
    download: str,
    package_url: str,
    source_info: str,
) -> dict:
    return {
        "name": name,
        "SPDXID": spdx_id,
        "versionInfo": version,
        "downloadLocation": download,
        "filesAnalyzed": False,
        "licenseConcluded": "NOASSERTION",
        "licenseDeclared": "NOASSERTION",
        "copyrightText": "NOASSERTION",
        "sourceInfo": source_info,
        "externalRefs": [{
            "referenceCategory": "PACKAGE-MANAGER",
            "referenceType": "purl",
            "referenceLocator": package_url,
        }],
    }


def main() -> int:
    if len(sys.argv) != 5:
        raise SystemExit(
            "usage: create-mi50-resolute-sbom.py ROOTFS IMAGE-MANIFEST.json IMAGE_SHA256 OUTPUT.spdx.json"
        )
    rootfs, manifest_path, image_sha, output = map(Path, sys.argv[1:])
    image_sha_text = str(image_sha)
    if not re.fullmatch(r"[0-9a-f]{64}", image_sha_text):
        raise SystemExit("IMAGE_SHA256 must be 64 lowercase hexadecimal characters")
    if not rootfs.is_dir():
        raise SystemExit(f"rootfs directory does not exist: {rootfs}")
    status_path = rootfs / "var/lib/dpkg/status"
    os_release = rootfs / "etc/os-release"
    if not status_path.is_file() or not os_release.is_file():
        raise SystemExit("rootfs must contain /var/lib/dpkg/status and /etc/os-release")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("image_sha256") != image_sha_text:
        raise SystemExit("image manifest SHA-256 does not match the supplied image")
    if manifest.get("board") != "orangepi5-plus":
        raise SystemExit("manifest does not describe the Orange Pi 5 Plus")
    if manifest.get("distribution") != "Ubuntu 26.04 Resolute":
        raise SystemExit("manifest does not describe Ubuntu 26.04 Resolute")

    source_commits = manifest.get("rocm_source_commits")
    if not isinstance(source_commits, dict) or set(source_commits) != set(SOURCE_COMPONENTS):
        raise SystemExit("manifest does not contain the complete pinned ROCm/BLAS source commit set")
    for key, commit in source_commits.items():
        if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit):
            raise SystemExit(f"invalid source pin for {key}: {commit!r}")

    packages: list[dict] = []
    relationships: list[dict] = []
    package_index = 0

    def add(record: dict) -> None:
        packages.append(record)
        relationships.append({
            "spdxElementId": "SPDXRef-DOCUMENT",
            "relationshipType": "DESCRIBES",
            "relatedSpdxElement": record["SPDXID"],
        })

    for fields in parse_control(status_path):
        if fields.get("Status") != "install ok installed":
            continue
        name = fields.get("Package")
        version = fields.get("Version")
        if not name or not version:
            continue
        arch = fields.get("Architecture", "unknown")
        package_index += 1
        add(package_record(
            f"SPDXRef-Package-{package_index:05d}",
            name,
            version,
            "NOASSERTION",
            purl(name, version, arch),
            "Installed Debian/Ubuntu package recorded in the target image dpkg status database"
            + (f"; source package: {fields['Source']}" if fields.get("Source") else ""),
        ))

    if not packages:
        raise SystemExit("target dpkg status database yielded no installed packages")

    def add_source(name: str, repository: str, commit: str, version: str) -> None:
        nonlocal package_index
        package_index += 1
        repo_url = f"https://github.com/{repository}"
        locator = f"pkg:github/{repository}@{commit}"
        add(package_record(
            f"SPDXRef-Package-{package_index:05d}",
            name,
            version,
            repo_url,
            locator,
            f"Source-built component; immutable Git commit {commit}; upstream repository {repo_url}",
        ))

    tag = str(manifest.get("rocm_source_tag", "unknown"))
    for key, (name, repository) in SOURCE_COMPONENTS.items():
        # The ROCm tag describes the coordinated stack, not each independent
        # upstream repository's own version. Use the immutable commit as the
        # package version so the SBOM does not mislabel msgpack-c, Tensile, etc.
        add_source(name, repository, source_commits[key], source_commits[key])

    armbian_commit = manifest.get("armbian_build_commit")
    mi50_commit = manifest.get("mi50_arm_commit")
    kernel_ref = manifest.get("kernel_source_ref", "")
    kernel_match = re.fullmatch(r"commit:([0-9a-f]{40})", str(kernel_ref))
    if not isinstance(armbian_commit, str) or not re.fullmatch(r"[0-9a-f]{40}", armbian_commit):
        raise SystemExit("manifest has no valid immutable Armbian build commit")
    if not isinstance(mi50_commit, str) or not re.fullmatch(r"[0-9a-f]{40}", mi50_commit):
        raise SystemExit("manifest has no valid mi50-arm source commit")
    if not kernel_match:
        raise SystemExit("manifest has no valid immutable Linux kernel source ref")

    add_source("Armbian build framework", "armbian/build", armbian_commit, armbian_commit)
    add_source("Linux kernel source", "torvalds/linux", kernel_match.group(1), str(manifest.get("kernel", "unknown")))
    add_source("mi50-arm image integration", "HelaFaye/mi50-arm", mi50_commit, mi50_commit)

    distro = {}
    for line in os_release.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            distro[key] = value.strip().strip('"')
    if distro.get("ID") != "ubuntu" or distro.get("VERSION_CODENAME") != "resolute":
        raise SystemExit("rootfs os-release is not Ubuntu Resolute")

    output_path = Path(output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    document = {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": f"MI50 Resolute Orange Pi 5 Plus image {image_sha_text}",
        "documentNamespace": f"https://spdx.org/spdxdocs/mi50-resolute-{image_sha_text}",
        "creationInfo": {
            "created": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "creators": ["Tool: mi50-arm-create-sbom/1.0"],
        },
        "documentComment": (
            "Artifact-derived package/source inventory. License and copyright "
            "fields are NOASSERTION; see the accompanying notice bundle for "
            "the exact installed and pinned-source license/copyright texts."
        ),
        "packages": packages,
        "relationships": relationships,
    }
    output_path.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"SPDX 2.3 SBOM: {output_path}")
    print(f"Installed OS packages: {package_index - len(SOURCE_COMPONENTS) - 3}")
    print(f"Pinned source components: {len(SOURCE_COMPONENTS) + 3}")
    print(f"Image SHA-256: {image_sha_text}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
