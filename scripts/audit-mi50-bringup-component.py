#!/usr/bin/env python3
"""Audit one independently built Armbian component for the MI50 bring-up image."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import io
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from typing import Any

SCHEMA = "mi50-bringup-component-audit-v2"
PIN_FILE = Path("armbian/config/mi50-bringup-source-pins.env")
KERNEL_PACKAGE = "linux-image-current-rockchip64"
UBOOT_PACKAGE = "linux-u-boot-orangepi5-plus-current"
FIRMWARE_PACKAGE = "armbian-firmware-full"
RK3588_DDR_BLOB_KEY = "MI50_RK3588_DDR_BLOB"


def kernel_source_evidence(text: str, url: str, commit: str) -> tuple[str | None, list[str], list[str]]:
    """Which Armbian 3342199 source path the kernel log shows, and what is missing.

    Always required: the configured KERNELSOURCE/KERNELBRANCH and the revision
    used. Then either fetch_from_repo fetching that commit from that URL, or,
    when the commit is already in the local clone (for example after an
    earlier attempt), Armbian's cache-hit line naming the commit together with
    the forced checkout of exactly that commit. A commit ID names its content,
    so both give the same source tree.
    """
    common = [
        f"KERNELSOURCE='{url}'",
        f"KERNELBRANCH='commit:{commit}'",
        f"Using Kernel git revision [ {commit} ",
    ]
    fetched = f"Fetching SHA1 of 'commit' '{commit}' [ {url} ]"
    cache_hit = any(
        "Git commit/sha1 already checked out [ kernel:" in line and f" commit:{commit} ]" in line
        for line in text.splitlines()
    )
    checkout = f"git --no-pager checkout -f -q {commit}"
    missing = [marker for marker in common if marker not in text]
    if fetched in text:
        return "fetched", common + [fetched], missing
    if cache_hit and checkout in text:
        cache_marker = f"Git commit/sha1 already checked out [ kernel:... commit:{commit} ]"
        return "local cache hit", common + [cache_marker, checkout], missing
    return None, common + [fetched], missing + [fetched]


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
        if args and args[0] == "git":
            # Armbian's Docker build leaves its source checkouts owned by
            # another uid, and git then refuses to read them ("dubious
            # ownership"). The audit only reads, so trust them for this
            # command alone, without touching the user's git config.
            args = ["git", "-c", "safe.directory=*", *args[1:]]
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

    runs_root: Path | None = None

    def find_passing_kernel_evidence(self, artifact_sha256: str) -> dict[str, Path] | None:
        """Newest earlier PASSING kernel audit that recorded this artifact."""
        if self.runs_root is None or not self.runs_root.is_dir():
            return None
        found = []
        for audit_path in self.runs_root.glob("*/kernel/audit.json"):
            try:
                document = json.loads(audit_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if document.get("component_status") != "PASS" or document.get("run_id") == self.run_id:
                continue
            if not any(a.get("kind") == "kernel-deb-tar" and a.get("sha256") == artifact_sha256
                       for a in document.get("artifacts", [])):
                continue
            log = audit_path.parent / "armbian-build.log"
            if log.is_file() and not document.get("details", {}).get("kernel_evidence_log"):
                found.append((audit_path.stat().st_mtime_ns, audit_path, log))
        if not found:
            return None
        _, audit_path, log = max(found)
        return {"audit": audit_path, "log": log, "log_ans": log.with_name("armbian-build.log.ans")}

    def record_artifact(self, path: Path, kind: str) -> None:
        self.artifacts.append({
            "kind": kind,
            "path": str(path),
            "filename": path.name,
            "size_bytes": path.stat().st_size,
            "sha256": self.sha256(path),
        })

    def latest_package(self, pattern: str) -> Path:
        # Armbian 3342199 writes artifacts to output/packages-hashed; older
        # frameworks used cache/packages-hashed. Search all, newest wins.
        # Single .deb artifacts (u-boot, firmware) are re-versioned into
        # output/debs and their hashed copy is deleted; deb-tar artifacts
        # (the kernel) stay in packages-hashed.
        roots = [self.build_root / "output/packages-hashed", self.build_root / "output/debs",
                 self.build_root / "cache/packages-hashed"]
        matches = [p for root in roots if root.is_dir() for p in root.rglob(pattern) if p.is_file()]
        if not matches:
            raise FileNotFoundError(
                f"No package matching {pattern!r} under " + " or ".join(str(r) for r in roots))
        matches.sort(key=lambda p: (p.stat().st_mtime_ns, str(p)))
        return matches[-1]

    def unpack_deb(self, package: Path, target: Path) -> None:
        """Extract a .deb's data archive, with dpkg-deb when the host has it.

        Non-Debian builders (the local launcher runs on any Docker host) have
        no dpkg-deb, so fall back to reading the ar archive directly: a .deb
        is `!<arch>` with debian-binary, control.tar* and data.tar*.
        """
        if shutil.which("dpkg-deb"):
            self.command(["dpkg-deb", "-x", str(package), str(target)])
            return
        # "r:*" reads plain, gzip, bzip2, xz and, from Python 3.14, zstd.
        with tarfile.open(fileobj=io.BytesIO(self.deb_member(package, "data.tar")), mode="r:*") as archive:
            archive.extractall(target, filter="data")

    @staticmethod
    def deb_member(package: Path, prefix: str) -> bytes:
        data = package.read_bytes()
        if not data.startswith(b"!<arch>\n"):
            raise ValueError(f"{package} is not an ar archive")
        offset = 8
        while offset + 60 <= len(data):
            header = data[offset:offset + 60]
            name = header[:16].decode("ascii").strip().rstrip("/")
            size = int(header[48:58].decode("ascii").strip())
            if name.startswith(prefix):
                return data[offset + 60:offset + 60 + size]
            offset += 60 + size + (size % 2)
        raise ValueError(f"{package} has no {prefix}* member")

    def deb_fields(self, package: Path, fields: list[str]) -> str:
        """`dpkg-deb -f PACKAGE FIELD...` output, with or without dpkg-deb."""
        if shutil.which("dpkg-deb"):
            return self.command(["dpkg-deb", "-f", str(package), *fields]).stdout
        with tarfile.open(fileobj=io.BytesIO(self.deb_member(package, "control.tar")), mode="r:*") as archive:
            member = next(m for m in archive.getmembers() if m.name.lstrip("./") == "control")
            control = archive.extractfile(member).read().decode("utf-8", errors="replace")
        values = dict(re.findall(r"(?m)^([A-Za-z0-9-]+):[ \t]*(.*)$", control))
        return "".join(f"{field}: {values[field]}\n" for field in fields if field in values)

    def find_git_source(
        self, repository: str, expected_commit: str, *, require_head: bool = True
    ) -> Path:
        source_root = self.build_root / "cache/sources"
        matches: list[Path] = []
        expected_url = repository.removesuffix(".git").rstrip("/")
        git_markers = sorted(source_root.rglob(".git")) if source_root.is_dir() else []
        candidates = sorted({marker.parent for marker in git_markers})
        for candidate in candidates:
            if candidate.is_symlink() or not candidate.is_dir():
                continue
            try:
                # Armbian's fetch_from_repo fetches by URL into bare repos and
                # worktrees without naming a remote, so its checkouts usually
                # have none. The commit SHA is what pins the source; the
                # stage audits check the requested URL in the build log. A
                # checkout that does name an origin must name the expected one.
                remotes = self.command(["git", "-C", str(candidate), "remote"]).stdout.split()
                if "origin" in remotes:
                    remote = self.command(["git", "-C", str(candidate), "remote", "get-url", "origin"]).stdout.strip()
                    if remote.removesuffix(".git").rstrip("/") != expected_url:
                        continue
                if require_head:
                    if self.git_commit(candidate) != expected_commit:
                        continue
                else:
                    # Armbian fetches armbian/firmware with do_checkout=no, then
                    # archives this exact object by SHA. Its working-tree HEAD
                    # is therefore not evidence of the selected archive commit.
                    self.command([
                        "git", "-C", str(candidate), "cat-file", "-e",
                        f"{expected_commit}^{{commit}}",
                    ])
            except (OSError, subprocess.CalledProcessError):
                continue
            matches.append(candidate)
        if len(matches) != 1:
            raise FileNotFoundError(
                f"Expected exactly one checkout for {repository}@{expected_commit}, found: "
                + ", ".join(str(path) for path in matches)
            )
        return matches[0]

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

        family_path = self.build_root / "userpatches/config/sources/families/rockchip-rk3588.conf"
        family_text = family_path.read_text(encoding="utf-8") if family_path.is_file() else ""
        expected_family_pins = {
            "rk3588-kernel-source-pin": f'declare -g KERNELBRANCH="commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}"',
            "rk3588-u-boot-source-pin": f'declare -g BOOTBRANCH="{pins["MI50_UBOOT_REF"]}"',
            "rk3588-rkbin-source-pin": f'declare -g RKBIN_GIT_REF="{pins["MI50_RKBIN_REF"]}"',
            "rk3588-linux-firmware-source-pin": f'declare -g MAINLINE_FIRMWARE_BRANCH="{pins["MI50_LINUX_FIRMWARE_REF"]}"',
            "rk3588-atf-source-pin": f'declare -g ATFBRANCH="{pins["MI50_ATF_REF"]}"',
            "rk3588-boot-scenario-guard": f'"${{BOOT_SCENARIO}}" == "{pins["MI50_RK3588_BOOT_SCENARIO"]}"',
        }
        for check_id, marker in expected_family_pins.items():
            self.check(check_id, marker in family_text,
                       "RK3588 family override selects the exact immutable component source",
                       expected=marker)

        self.sources["kernel"] = {
            "repository": pins["MI50_KERNEL_SOURCE_URL"],
            "ref": f'commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}',
            "commit": pins["MI50_KERNEL_SOURCE_COMMIT"],
        }
        self.sources["u_boot"] = {
            "repository": pins["MI50_UBOOT_SOURCE_URL"],
            "ref": pins["MI50_UBOOT_REF"],
            "commit": pins["MI50_UBOOT_COMMIT"],
        }
        self.sources["rkbin"] = {
            "repository": pins["MI50_RKBIN_SOURCE_URL"],
            "ref": pins["MI50_RKBIN_REF"],
            "commit": pins["MI50_RKBIN_COMMIT"],
            "ddr_blob": pins[RK3588_DDR_BLOB_KEY],
        }
        self.sources["atf"] = {
            "repository": pins["MI50_ATF_SOURCE_URL"],
            "ref": pins["MI50_ATF_REF"],
            "commit": pins["MI50_ATF_COMMIT"],
        }
        self.sources["armbian_firmware"] = {
            "repository": pins["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"],
            "ref": pins["MI50_ARMBIAN_FIRMWARE_REF"],
            "commit": pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
        }
        self.sources["linux_firmware"] = {
            "repository": pins["MI50_LINUX_FIRMWARE_SOURCE_URL"],
            "ref": pins["MI50_LINUX_FIRMWARE_REF"],
            "commit": pins["MI50_LINUX_FIRMWARE_COMMIT"],
        }

    def audit_kernel(self, pins: dict[str, str], repo_commit: str,
                     build_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        kernel_source = self.find_git_source(pins["MI50_KERNEL_SOURCE_URL"], pins["MI50_KERNEL_SOURCE_COMMIT"])
        self.sources["kernel"]["checkout"] = str(kernel_source)
        self.check("kernel-source-checkout", self.git_commit(kernel_source) == pins["MI50_KERNEL_SOURCE_COMMIT"],
                   "Kernel source checkout matches the immutable Linux pin",
                   expected=pins["MI50_KERNEL_SOURCE_COMMIT"], actual=self.git_commit(kernel_source),
                   path=str(kernel_source))
        source_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        self.check("kernel-build-log", bool(source_text),
                   "Armbian kernel build log was retained", log=str(build_log))
        url, commit = pins["MI50_KERNEL_SOURCE_URL"], pins["MI50_KERNEL_SOURCE_COMMIT"]
        artifact = self.latest_package("kernel-rockchip64-current_*.tar")
        self.record_artifact(artifact, "kernel-deb-tar")
        artifact_sha256 = self.artifacts[-1]["sha256"]
        if f"Using Kernel git revision [ {commit} " not in source_text \
                and "re-version 'kernel-rockchip64-current(deb-tar)::" in source_text:
            # Armbian reused an already-built kernel artifact, so this run's
            # log has no build in it. Accept that only when an earlier PASSING
            # kernel audit recorded this exact artifact (same SHA-256), and
            # check the source and patch evidence in that run's retained log.
            evidence = self.find_passing_kernel_evidence(artifact_sha256)
            self.check("kernel-artifact-reuse-evidence", evidence is not None,
                       "Reused kernel artifact matches an earlier passing kernel audit with retained build log",
                       artifact_sha256=artifact_sha256, runs_root=str(self.runs_root),
                       evidence=None if evidence is None else {k: str(v) for k, v in evidence.items()})
            if evidence is not None:
                source_text = evidence["log"].read_text(encoding="utf-8", errors="replace")
                self.details["kernel_evidence_log"] = str(evidence["log"])
                self.details["kernel_evidence_log_sha256"] = self.sha256(evidence["log"])
                self.details["kernel_evidence_audit"] = str(evidence["audit"])
        source_path, kernel_fetch_markers, missing = kernel_source_evidence(source_text, url, commit)
        self.details["kernel_source_path"] = source_path
        self.check("kernel-source-ref-in-log", not missing,
                   "Kernel build log records the pinned source URL, the immutable commit fetched from it "
                   "or checked out from Armbian's local cache, and the revision used",
                   expected=kernel_fetch_markers, missing=missing, path=source_path)
        patch_name = "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts"
        self.check("gtt-patch-in-log", patch_name in source_text,
                   "Kernel build log records application of the MI50 non-coherent GTT patch",
                   patch=patch_name)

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
            control = self.deb_fields(pkg, ["Package", "Version", "Architecture"])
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
            metadata_files = sorted(root.rglob("u-boot-metadata.sh"))
            self.check("u-boot-metadata", bool(metadata_files),
                       "U-Boot package contains Armbian source metadata",
                       metadata_files=[str(p.relative_to(root)) for p in metadata_files])
            if metadata_files:
                metadata = metadata_files[0].read_text(encoding="utf-8", errors="replace")
                for variable, expected in (
                    ("UBOOT_GIT_REVISION", pins["MI50_UBOOT_COMMIT"]),
                    ("UBOOT_GIT_SOURCE", pins["MI50_UBOOT_SOURCE_URL"]),
                    ("UBOOT_GIT_BRANCH", pins["MI50_UBOOT_REF"]),
                ):
                    found = re.search(rf'(?m)^\s*declare\s+{variable}="([^"]+)"', metadata)
                    actual = found.group(1) if found else "not-recorded"
                    self.check(f"u-boot-{variable.lower()}",
                               actual == expected,
                               f"U-Boot metadata pins {variable}",
                               expected=expected, actual=actual)
            binaries = {}
            for filename in ("u-boot-rockchip.bin", "u-boot-rockchip-spi.bin"):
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

        u_boot_root = self.find_git_source(pins["MI50_UBOOT_SOURCE_URL"], pins["MI50_UBOOT_COMMIT"])
        atf_root = self.find_git_source(pins["MI50_ATF_SOURCE_URL"], pins["MI50_ATF_COMMIT"])
        rkbin_root = self.find_git_source(pins["MI50_RKBIN_SOURCE_URL"], pins["MI50_RKBIN_COMMIT"])
        self.sources["u_boot"]["checkout"] = str(u_boot_root)
        self.sources["atf"]["checkout"] = str(atf_root)
        self.sources["rkbin"]["checkout"] = str(rkbin_root)
        commit_id = (rkbin_root / ".commit_id").read_text(encoding="utf-8").strip() if (rkbin_root / ".commit_id").is_file() else "missing"
        self.check("rkbin-tool-installed-commit", commit_id == pins["MI50_RKBIN_COMMIT"],
                   "Rockchip host tooling was installed from the pinned rkbin commit",
                   expected=pins["MI50_RKBIN_COMMIT"], actual=commit_id)
        binary_hashes = {}
        for blob_key in (RK3588_DDR_BLOB_KEY,):
            relative = Path(pins[blob_key])
            path = rkbin_root / relative
            exists = path.is_file() and path.stat().st_size > 0
            digest = self.sha256(path) if exists else None
            self.check(f"rkbin-{relative.name}", exists,
                       f"Pinned rkbin contains {relative.as_posix()}",
                       path=str(path), sha256=digest, size_bytes=path.stat().st_size if exists else 0)
            if exists:
                binary_hashes[relative.as_posix()] = {"sha256": digest, "size_bytes": path.stat().st_size}
        self.details["rkbin_binary_hashes"] = binary_hashes

        log_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        self.check("bootchain-build-log", bool(log_text),
                   "Armbian boot-chain build log was retained", log=str(build_log))
        # Armbian does not log BOOT_SCENARIO itself (the family override
        # exits unless it is the pinned scenario), but its change-tracking and
        # u-boot build lines show what tpl-blob-atf-mainline means: mainline
        # U-Boot and TF-A pinned to exact commits, BL31 built from TF-A, and
        # the Rockchip DDR blob as TPL.
        scenario_markers = [
            f"ATF_COMPILE='yes'",
            f"BOOTSOURCE='{pins['MI50_UBOOT_SOURCE_URL']}'",
            f"BOOTBRANCH='{pins['MI50_UBOOT_REF']}'",
            f"ATFBRANCH='{pins['MI50_ATF_REF']}'",
            "BL31=bl31.elf",
            f"ROCKCHIP_TPL=/armbian/cache/sources/rkbin-tools/{pins[RK3588_DDR_BLOB_KEY]}",
        ]
        missing_scenario = [marker for marker in scenario_markers if marker not in log_text]
        self.check("bootchain-log-boot-scenario", not missing_scenario,
                   "Armbian built the pinned RK3588 DDR-blob plus mainline TF-A boot scenario",
                   scenario=pins["MI50_RK3588_BOOT_SCENARIO"], expected=scenario_markers,
                   missing=missing_scenario)
        self.check("bootchain-log-rk3588-ddr-blob", Path(pins[RK3588_DDR_BLOB_KEY]).name in log_text,
                   "Boot-chain log records the pinned Rockchip DDR blob")
        self.check("bootchain-log-uboot", "compile_uboot" in log_text,
                   "Boot-chain log records the U-Boot build stage")
        self.check("bootchain-atf-compiled", "compile_atf" in log_text,
                   "Boot-chain log records the mainline Trusted Firmware-A build stage")
        self.details["trusted_firmware_a"] = {
            "compiled": True,
            "reason": "Armbian's Orange Pi 5 Plus current boot chain builds BL31 from mainline TF-A",
            "repository": pins["MI50_ATF_SOURCE_URL"],
            "commit": pins["MI50_ATF_COMMIT"],
        }

    def audit_firmware(self, pins: dict[str, str], repo_commit: str,
                       build_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        package = self.latest_package("armbian-firmware-full_*.deb")
        self.record_artifact(package, "full-firmware-deb")
        sources = self.build_root / "cache/sources"
        firmware_sources = (
            ("armbian-firmware", pins["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"], pins["MI50_ARMBIAN_FIRMWARE_COMMIT"]),
            ("linux-firmware", pins["MI50_LINUX_FIRMWARE_SOURCE_URL"], pins["MI50_LINUX_FIRMWARE_COMMIT"]),
        )
        armbian_path = self.find_git_source(
            pins["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"],
            pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
            require_head=False,
        )
        head_result = subprocess.run(
            ["git", "-C", str(armbian_path), "rev-parse", "HEAD"],
            check=False, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        armbian_head = head_result.stdout.strip() if head_result.returncode == 0 else None
        self.sources["armbian_firmware"]["checkout"] = str(armbian_path)
        self.sources["armbian_firmware"]["checkout_head"] = armbian_head
        self.check(
            "armbian-firmware-commit-object",
            True,
            "Exact Armbian firmware archive commit exists in the fetched Git object database",
            expected=pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
            checkout_head=armbian_head,
            path=str(armbian_path),
        )

        linux_path = self.find_git_source(
            pins["MI50_LINUX_FIRMWARE_SOURCE_URL"],
            pins["MI50_LINUX_FIRMWARE_COMMIT"],
        )
        self.sources["linux_firmware"]["checkout"] = str(linux_path)
        self.check(
            "linux-firmware-source-commit",
            self.git_commit(linux_path) == pins["MI50_LINUX_FIRMWARE_COMMIT"],
            "Linux firmware checkout matches its immutable pin",
            expected=pins["MI50_LINUX_FIRMWARE_COMMIT"],
            actual=self.git_commit(linux_path),
            path=str(linux_path),
        )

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
                   pins["MI50_ARMBIAN_FIRMWARE_REF"] in log_text
                   and pins["MI50_ARMBIAN_FIRMWARE_COMMIT"] in log_text
                   and pins["MI50_LINUX_FIRMWARE_REF"] in log_text
                   and pins["MI50_LINUX_FIRMWARE_COMMIT"] in log_text,
                   "Firmware build log records both selected immutable refs and resolved commits",
                   armbian_firmware_ref=pins["MI50_ARMBIAN_FIRMWARE_REF"],
                   armbian_firmware_commit=pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
                   linux_firmware_ref=pins["MI50_LINUX_FIRMWARE_REF"],
                   linux_firmware_commit=pins["MI50_LINUX_FIRMWARE_COMMIT"])
        self.check(
            "armbian-firmware-archive-log",
            # Logged as `git -C .../armbian-firmware-git archive --format=tar <sha>`.
            f'armbian-firmware-git archive --format=tar {pins["MI50_ARMBIAN_FIRMWARE_COMMIT"]}' in log_text,
            "Armbian build log shows the pinned firmware commit being archived into the package",
            expected_commit=pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
        )
        self.check(
            "linux-firmware-install-log",
            "make DESTDIR=" in log_text and "FIRMWAREDIR=/lib/firmware install" in log_text,
            "Armbian build log shows make install from the exact checked-out Linux firmware tree",
        )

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
    parser.add_argument("--runs-root", type=Path,
                        help="directory of earlier bring-up runs, for reused-kernel evidence")
    args = parser.parse_args()

    audit = Audit(args.stage, args.repo_root.resolve(), args.build_root.resolve(), args.run_id)
    audit.repo_commit = args.repo_commit
    audit.runs_root = args.runs_root.resolve() if args.runs_root else None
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
