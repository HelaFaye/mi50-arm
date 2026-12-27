#!/usr/bin/env python3
"""Audit one independently built Armbian component for the MI50 bring-up image."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
from typing import Any

SCHEMA = "mi50-bringup-component-audit-v1"
PIN_FILE = Path("armbian/config/mi50-bringup-source-pins.env")
KERNEL_PACKAGE = "linux-image-current-rockchip64"
UBOOT_PACKAGE = "linux-u-boot-orangepi5-plus-current"
FIRMWARE_PACKAGE = "armbian-firmware-full"
RK3588_DDR_BLOB = "rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.20_20250926.bin"
RK3588_BL31_BLOB = "rk3588_bl31_v1.48.elf"


class Audit:
    def __init__(self, stage: str, repo_root: Path, build_root: Path, run_id: str):
        self.stage = stage
        self.repo_root = repo_root
        self.build_root = build_root
        self.run_id = run_id
        self.checks: list[dict[str, Any]] = []
        self.artifacts: list[dict[str, Any]] = []
        self.sources: dict[str, Any] = {}
        self.details: dict[str, Any] = {}

    def check(self, check_id: str, passed: bool, message: str, **details: Any) -> None:
        self.checks.append({
            "id": check_id,
            "status": "PASS" if passed else "FAIL",
            "message": message,
            "details": details,
        })

    @property
    def passed(self) -> bool:
        return bool(self.checks) and all(item["status"] == "PASS" for item in self.checks)

    def command(self, args: list[str], cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            args, cwd=cwd, check=True, text=True, errors="replace",
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )

    def git_commit(self, path: Path) -> str:
        return self.command(["git", "-C", str(path), "rev-parse", "HEAD"]).stdout.strip()

    def sha256(self, path: Path) -> str:
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        return digest.hexdigest()

    def load_pins(self) -> dict[str, str]:
        pins: dict[str, str] = {}
        for raw in (self.repo_root / PIN_FILE).read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            key, separator, value = line.partition("=")
            if not separator or not re.fullmatch(r"MI50_[A-Z0-9_]+", key):
                raise ValueError(f"Malformed source pin line: {raw!r}")
            pins[key] = value.strip()
        return pins

    def record_artifact(self, path: Path, kind: str) -> None:
        self.artifacts.append({
            "kind": kind,
            "path": str(path),
            "filename": path.name,
            "size_bytes": path.stat().st_size,
            "sha256": self.sha256(path),
        })

    def latest_package(self, pattern: str) -> Path:
        package_root = self.build_root / "cache/packages-hashed"
        matches = [p for p in package_root.rglob(pattern) if p.is_file()]
        if not matches:
            raise FileNotFoundError(f"No package matching {pattern!r} under {package_root}")
        matches.sort(key=lambda p: (p.stat().st_mtime_ns, str(p)))
        return matches[-1]

    def unpack_deb(self, package: Path, target: Path) -> None:
        self.command(["dpkg-deb", "-x", str(package), str(target)])

    def package_tar_members(self, package_tar: Path, target: Path) -> list[Path]:
        extracted: list[Path] = []
        with tarfile.open(package_tar, "r:*") as archive:
            members = archive.getmembers()
            for member in members:
                name = Path(member.name)
                if name.is_absolute() or ".." in name.parts:
                    raise ValueError(f"Unsafe path inside Armbian kernel artifact: {member.name}")
            archive.extractall(target)
        extracted.extend(path for path in target.rglob("*.deb") if path.is_file())
        return extracted

    def verify_common(self, pins: dict[str, str], repo_commit: str) -> None:
        self.check("repo-clean-commit", bool(re.fullmatch(r"[0-9a-f]{40}", repo_commit)),
                   "MI50 source revision is an immutable commit", commit=repo_commit)
        armbian_ref = self.git_commit(self.build_root)
        self.sources["armbian"] = {
            "repository": "https://github.com/armbian/build.git",
            "commit": armbian_ref,
        }
        expected = pins["MI50_ARMBIAN_FRAMEWORK_COMMIT"]
        self.check("armbian-framework-pin", armbian_ref == expected,
                   "Armbian framework checkout matches the pinned source",
                   expected=expected, actual=armbian_ref)

        kernel_family = self.build_root / "userpatches/config/sources/families/rockchip-rk3588.conf"
        expected_kernel = f'declare -g KERNELBRANCH="commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}"'
        family_text = kernel_family.read_text(encoding="utf-8") if kernel_family.is_file() else ""
        self.check("rk3588-kernel-source-pin", expected_kernel in family_text,
                   "RK3588 family override selects the pinned Linux commit",
                   expected=pins["MI50_KERNEL_SOURCE_COMMIT"])

        self.sources["kernel"] = {
            "repository": "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git",
            "commit": pins["MI50_KERNEL_SOURCE_COMMIT"],
        }
        self.sources["u_boot"] = {
            "repository": "https://github.com/u-boot/u-boot.git",
            "ref": pins["MI50_UBOOT_REF"],
            "commit": pins["MI50_UBOOT_COMMIT"],
        }
        self.sources["trusted_firmware_a"] = {
            "repository": "https://github.com/ARM-software/arm-trusted-firmware.git",
            "ref": pins["MI50_ATF_REF"],
            "commit": pins["MI50_ATF_COMMIT"],
        }
        self.sources["rkbin"] = {
            "repository": "https://github.com/armbian/rkbin.git",
            "commit": pins["MI50_RKBIN_COMMIT"],
        }
        self.sources["armbian_firmware"] = {
            "repository": "https://github.com/armbian/firmware.git",
            "commit": pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
        }
        self.sources["linux_firmware"] = {
            "repository": "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git",
            "ref": pins["MI50_LINUX_FIRMWARE_REF"],
            "commit": pins["MI50_LINUX_FIRMWARE_COMMIT"],
        }

    def audit_kernel(self, pins: dict[str, str], repo_commit: str,
                     build_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        source_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        self.check("kernel-build-log", bool(source_text),
                   "Armbian kernel build log was retained", log=str(build_log))
        self.check("kernel-source-ref-in-log",
                   f'KERNELBRANCH=\'commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}\'' in source_text
                   or f'KERNELBRANCH="commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}"' in source_text,
                   "Kernel build log records the exact Linux source pin",
                   expected=pins["MI50_KERNEL_SOURCE_COMMIT"])
        patch_name = "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts"
        self.check("gtt-patch-in-log", patch_name in source_text,
                   "Kernel build log records application of the MI50 non-coherent GTT patch",
                   patch=patch_name)

        artifact = self.latest_package("kernel-rockchip64-current_*.tar")
        self.record_artifact(artifact, "kernel-deb-tar")
        with tempfile.TemporaryDirectory(prefix="mi50-kernel-audit-") as tmp:
            extracted = Path(tmp)
            debs = self.package_tar_members(artifact, extracted)
            image_debs = [p for p in debs if p.name.startswith(KERNEL_PACKAGE + "_")]
            self.check("kernel-image-deb", len(image_debs) == 1,
                       "Kernel artifact contains exactly one linux-image package",
                       packages=[p.name for p in image_debs])
            if not image_debs:
                return
            pkg = image_debs[0]
            control = self.command(["dpkg-deb", "-f", str(pkg), "Package", "Version", "Architecture"]).stdout
            self.details["kernel_package_control"] = control.strip()
            package_root = extracted / "kernel-image"
            self.unpack_deb(pkg, package_root)
            configs = sorted(package_root.glob("boot/config-*"))
            self.check("kernel-config-installed", bool(configs),
                       "Kernel image package contains its exact build configuration",
                       config_paths=[str(p.relative_to(package_root)) for p in configs])
            if configs:
                config = configs[0].read_text(encoding="utf-8", errors="replace")
                for option, expected in (
                    ("CONFIG_DRM_AMDGPU", "m"),
                    ("CONFIG_DRM_AMDGPU_USERPTR", "y"),
                    ("CONFIG_HSA_AMD", "y"),
                    ("CONFIG_HSA_AMD_SVM", "y"),
                ):
                    value_match = re.search(rf"(?m)^{option}=(.*)$", config)
                    actual = value_match.group(1) if value_match else "not-set"
                    self.check(f"kernel-config-{option.lower()}",
                               actual == expected,
                               f"{option} is built as {expected}",
                               expected=expected, actual=actual)
            modules = sorted(package_root.glob("lib/modules/**/amdgpu.ko*"))
            self.check("amdgpu-module-packaged", bool(modules),
                       "Kernel image package contains the AMDGPU module",
                       modules=[str(p.relative_to(package_root)) for p in modules])

    def audit_bootchain(self, pins: dict[str, str], repo_commit: str,
                        build_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        package = self.latest_package("linux-u-boot-orangepi5-plus-current_*.deb")
        self.record_artifact(package, "u-boot-deb")
        with tempfile.TemporaryDirectory(prefix="mi50-bootchain-audit-") as tmp:
            root = Path(tmp)
            self.unpack_deb(package, root)
            metadata_files = sorted(root.glob("usr/lib/linux-u-boot-current-orangepi5-plus/u-boot-metadata.sh"))
            self.check("u-boot-metadata", bool(metadata_files),
                       "U-Boot package contains Armbian source metadata",
                       metadata_files=[str(p.relative_to(root)) for p in metadata_files])
            if metadata_files:
                metadata = metadata_files[0].read_text(encoding="utf-8", errors="replace")
                for variable, expected in (
                    ("UBOOT_GIT_REVISION", pins["MI50_UBOOT_COMMIT"]),
                    ("UBOOT_GIT_BRANCH", pins["MI50_UBOOT_REF"]),
                ):
                    found = re.search(rf'(?m)^\s*declare\s+{variable}="([^"]+)"', metadata)
                    actual = found.group(1) if found else "not-recorded"
                    self.check(f"u-boot-{variable.lower()}",
                               actual == expected,
                               f"U-Boot metadata pins {variable}",
                               expected=expected, actual=actual)
            binaries = {}
            for filename in ("idbloader.img", "u-boot.itb"):
                matches = sorted(root.rglob(filename))
                self.check(f"u-boot-binary-{filename.replace('.', '-')}",
                           bool(matches),
                           f"U-Boot package contains {filename}",
                           paths=[str(p.relative_to(root)) for p in matches])
                binaries[filename] = [
                    {"path": str(p.relative_to(root)), "sha256": self.sha256(p), "size_bytes": p.stat().st_size}
                    for p in matches
                ]
            self.details["u_boot_binary_files"] = binaries

        source_roots = self.build_root / "cache/sources"
        source_paths = {
            "u_boot": source_roots / "u-boot-orangepi5-plus",
            "trusted_firmware_a": source_roots / "arm-trusted-firmware",
            "rkbin": source_roots / "rkbin-tools",
        }
        for name, path in source_paths.items():
            exists = path.is_dir()
            actual = self.git_commit(path) if exists else "missing"
            expected_key = {
                "u_boot": "MI50_UBOOT_COMMIT",
                "trusted_firmware_a": "MI50_ATF_COMMIT",
                "rkbin": "MI50_RKBIN_COMMIT",
            }[name]
            expected = pins[expected_key]
            self.check(f"{name}-source-commit", exists and actual == expected,
                       f"{name} source checkout matches its immutable pin",
                       expected=expected, actual=actual, path=str(path))
        rkbin_root = source_paths["rkbin"]
        commit_id = (rkbin_root / ".commit_id").read_text(encoding="utf-8").strip() if (rkbin_root / ".commit_id").is_file() else "missing"
        self.check("rkbin-tool-installed-commit", commit_id == pins["MI50_RKBIN_COMMIT"],
                   "Rockchip host tooling was installed from the pinned rkbin commit",
                   expected=pins["MI50_RKBIN_COMMIT"], actual=commit_id)
        binary_hashes = {}
        for filename in (RK3588_DDR_BLOB, RK3588_BL31_BLOB):
            path = rkbin_root / "rk35" / filename
            exists = path.is_file() and path.stat().st_size > 0
            digest = self.sha256(path) if exists else None
            self.check(f"rkbin-{filename}", exists,
                       f"Pinned rkbin contains {filename}",
                       path=str(path), sha256=digest, size_bytes=path.stat().st_size if exists else 0)
            if exists:
                binary_hashes[filename] = {"sha256": digest, "size_bytes": path.stat().st_size}
        self.details["rkbin_binary_hashes"] = binary_hashes

        log_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        self.check("bootchain-build-log", bool(log_text),
                   "Armbian boot-chain build log was retained", log=str(build_log))
        for marker, label in (
            ("compile_atf", "Trusted Firmware-A build stage"),
            ("compile_uboot", "U-Boot build stage"),
        ):
            self.check(f"bootchain-log-{marker}", marker in log_text,
                       f"Boot-chain log records {label}", marker=marker)

    def audit_firmware(self, pins: dict[str, str], repo_commit: str,
                       build_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        package = self.latest_package("armbian-firmware-full_*.deb")
        self.record_artifact(package, "full-firmware-deb")
        sources = self.build_root / "cache/sources"
        for name, folder, expected in (
            ("armbian-firmware", "armbian-firmware-git", pins["MI50_ARMBIAN_FIRMWARE_COMMIT"]),
            ("linux-firmware", "linux-firmware-git", pins["MI50_LINUX_FIRMWARE_COMMIT"]),
        ):
            path = sources / folder
            exists = path.is_dir()
            actual = self.git_commit(path) if exists else "missing"
            self.check(f"{name}-source-commit", exists and actual == expected,
                       f"{name} firmware source matches its immutable pin",
                       expected=expected, actual=actual, path=str(path))

        with tempfile.TemporaryDirectory(prefix="mi50-firmware-audit-") as tmp:
            root = Path(tmp)
            self.unpack_deb(package, root)
            firmware_root = root / "lib/firmware/amdgpu"
            if not firmware_root.exists():
                firmware_root = root / "usr/lib/firmware/amdgpu"
            blobs = sorted(
                path for path in firmware_root.glob("vega20_*")
                if path.is_file() or path.is_symlink()
            ) if firmware_root.is_dir() else []
            self.check("vega20-firmware-present", bool(blobs),
                       "Full firmware package contains Vega20 firmware required by AMDGPU",
                       firmware_directory=str(firmware_root),
                       files=[path.name for path in blobs])
            self.details["vega20_firmware"] = [
                {
                    "name": path.name,
                    "sha256": self.sha256(path.resolve()) if path.is_file() else None,
                    "size_bytes": path.stat().st_size if path.is_file() else 0,
                    "symlink": os.readlink(path) if path.is_symlink() else None,
                }
                for path in blobs
            ]

        log_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        self.check("firmware-build-log", bool(log_text),
                   "Armbian firmware build log was retained", log=str(build_log))
        self.check("firmware-pin-in-build-log",
                   pins["MI50_ARMBIAN_FIRMWARE_COMMIT"] in log_text
                   and pins["MI50_LINUX_FIRMWARE_REF"].split(":", 1)[-1] in log_text,
                   "Firmware build log records the pinned Armbian and upstream firmware references",
                   armbian_firmware=pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
                   linux_firmware_ref=pins["MI50_LINUX_FIRMWARE_REF"])

    def as_document(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "stage": self.stage,
            "run_id": self.run_id,
            "audited_utc": datetime.now(timezone.utc).isoformat(),
            "component_status": "PASS" if self.passed else "FAIL",
            "repo_commit": self.repo_commit,
            "armbian_commit": self.sources.get("armbian", {}).get("commit"),
            "sources": self.sources,
            "artifacts": self.artifacts,
            "details": self.details,
            "checks": self.checks,
        }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage", choices=("kernel", "bootchain", "firmware"), required=True)
    parser.add_argument("--repo-root", type=Path, required=True)
    parser.add_argument("--build-root", type=Path, required=True)
    parser.add_argument("--build-log", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--repo-commit", required=True)
    parser.add_argument("--run-id", required=True)
    args = parser.parse_args()

    audit = Audit(args.stage, args.repo_root.resolve(), args.build_root.resolve(), args.run_id)
    audit.repo_commit = args.repo_commit
    try:
        pins = audit.load_pins()
        if args.stage == "kernel":
            audit.audit_kernel(pins, args.repo_commit, args.build_log)
        elif args.stage == "bootchain":
            audit.audit_bootchain(pins, args.repo_commit, args.build_log)
        else:
            audit.audit_firmware(pins, args.repo_commit, args.build_log)
    except Exception as exc:
        audit.check("audit-execution", False, "Component audit raised an exception", error=f"{type(exc).__name__}: {exc}")

    document = audit.as_document()
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({
        "stage": args.stage,
        "status": document["component_status"],
        "checks": len(audit.checks),
        "passed": sum(item["status"] == "PASS" for item in audit.checks),
        "failed": sum(item["status"] == "FAIL" for item in audit.checks),
        "report": str(args.report),
    }, indent=2))
    return 0 if audit.passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
