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

SCHEMA = "mi50-bringup-component-audit-v2"
PIN_FILE = Path("armbian/config/mi50-bringup-source-pins.env")
KERNEL_PACKAGE = "linux-image-current-rockchip64"
UBOOT_PACKAGE = "linux-u-boot-orangepi5-plus-current"
FIRMWARE_PACKAGE = "armbian-firmware-full"
RK3588_DDR_BLOB_KEY = "MI50_RK3588_DDR_BLOB"
RK3588_BL31_BLOB_KEY = "MI50_RK3588_BL31_BLOB"
RK3588_IDBLOADER_INIT_DATA_OFFSET = 4 * 512
ANSI_CSI_ESCAPE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")

def strip_ansi_csi(text: str) -> str:
    """Remove ANSI CSI sequences from a derived terminal-log parsing copy."""
    return ANSI_CSI_ESCAPE.sub("", text)


def artifact_is_newer_than_marker(artifact_path: Path, marker_path: Path) -> bool:
    """Reject an artifact that predates this stage's explicit build-start marker."""
    try:
        if artifact_path.is_symlink() or marker_path.is_symlink():
            return False
        if not artifact_path.is_file() or not marker_path.is_file():
            return False
        return artifact_path.stat().st_mtime_ns > marker_path.stat().st_mtime_ns
    except OSError:
        return False


def object_is_newer_than_source(object_path: Path, source_path: Path) -> bool:
    """Require a compiled object to postdate the patched source it was built from."""
    try:
        if object_path.is_symlink() or source_path.is_symlink():
            return False
        if not object_path.is_file() or not source_path.is_file():
            return False
        return object_path.stat().st_mtime_ns > source_path.stat().st_mtime_ns
    except OSError:
        return False


def vega20_diagnostic_source_evidence(
    virt_source_text: str, device_source_text: str
) -> dict[str, bool]:
    """Verify the diagnostic patch's semantic additions in the final patched source.

    Armbian applies subsequent kernel patch series after the MI50 patch, so a
    reverse-diff check can fail even when these additions remain intact.
    """
    bar_resource_windows = all(
        f"pci_resource_{operation}(adev->pdev, {index})" in virt_source_text
        for index in (0, 2, 5)
        for operation in ("start", "end", "flags")
    )
    return {
        "pci_header": "#include <linux/pci.h>" in virt_source_text,
        "vf_register_state": all(token in virt_source_text for token in (
            "SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]",
            "reg == 0xffffffffU",
            "!!(reg & 1)",
            "!!(reg & 0x80000000)",
        )),
        "pci_command_state": all(token in virt_source_text for token in (
            "pci_read_config_word(adev->pdev,",
            "PCI_COMMAND_status=%d",
            "PCI_COMMAND_MEMORY",
            "PCI_COMMAND_MASTER",
        )),
        "bar_resource_windows": (
            bar_resource_windows
            and all(f"BAR{index}={{start=" in virt_source_text for index in (0, 2, 5))
        ),
        "mcbp_decision": all(token in device_source_text for token in (
            "if (adev->asic_type == CHIP_VEGA20)",
            "MCBP diagnostic: parameter=%d detected_vf=%u enabled=%u",
            "amdgpu_mcbp",
            "amdgpu_sriov_vf(adev)",
            "adev->gfx.mcbp",
        )),
    }


def bootchain_command_log_evidence(command_log_text: str, pins: dict[str, str]) -> dict[str, bool]:
    """Parse Armbian lifecycle markers from a color-free copy of command.log."""
    text = strip_ansi_csi(command_log_text)
    return {
        "spl_blobs_scenario": bool(re.search(
            r"\bboots with\s+spl-blobs\s+scenario\b", text, re.IGNORECASE
        )),
        "rk3588_bl31_blob": Path(pins[RK3588_BL31_BLOB_KEY]).name in text,
        "uboot_compile": bool(re.search(r"\bCompiling\s+u-boot\s*\[", text, re.IGNORECASE)),
        "atf_compile": bool(re.search(r"\bcompile_atf\b", text, re.IGNORECASE)),
    }


def rk3588_idbloader_contains_ddr_blob(idbloader_image: bytes, ddr_blob: bytes) -> bool:
    """Verify pinned DDR bytes at RK3588's 0x800-byte Rockchip init-data offset.

    The pinned Radxa U-Boot tools/rkcommon.h defines RK_INIT_OFFSET=4 and
    RK_BLK_SIZE=512; tools/rkcommon.c copies the rksd init file verbatim after
    the 2 KiB header when constructing the Rockchip IDB loader image.
    """
    if not ddr_blob:
        return False
    start = RK3588_IDBLOADER_INIT_DATA_OFFSET
    return idbloader_image[start:start + len(ddr_blob)] == ddr_blob



def firmware_cache_command_log_evidence(
    command_log_text: str, pins: dict[str, str], original_hash: str
) -> dict[str, Any]:
    """Validate Armbian's remote OCI firmware cache provenance from raw command.log."""
    text = strip_ansi_csi(command_log_text)
    artifact_ref = f"ghcr.io/armbian/os/armbian-firmware-full:{original_hash}"
    available_blocks = re.findall(
        r"Artifact is available in remote cache\s*\[(.*?)\]",
        text,
        flags=re.IGNORECASE | re.DOTALL,
    )
    manifest_block = available_blocks[0] if len(available_blocks) == 1 else ""

    def unique_match(pattern: str, source: str) -> str | None:
        values = list(dict.fromkeys(re.findall(pattern, source, flags=re.IGNORECASE)))
        return values[0] if len(values) == 1 else None

    tag_match = re.fullmatch(
        r"(?P<generation>[0-9]+)-SA(?P<armbian>[0-9a-f]{4})"
        r"-SM(?P<linux>[0-9a-f]{4})-B(?P<framework>[0-9a-f]{4})"
        r"-R(?P<release>[A-Za-z0-9]+)",
        original_hash,
    )
    armbian_revision = unique_match(
        r"Armbian firmware git revision\s*['\"]?\s*([0-9a-f]{40})",
        manifest_block,
    )
    linux_revision = unique_match(
        r"(?:Mainline|Linux) firmware git revision\s*['\"]?\s*([0-9a-f]{40})",
        manifest_block,
    )
    framework_hash = unique_match(
        r"framework bash hash\s*['\"]?\s*([0-9a-f]{16,64})",
        manifest_block,
    )
    oras_refs = re.findall(
        r"ORAS manifest from\s+(ghcr\.io/armbian/os/armbian-firmware-full:[A-Za-z0-9._-]+)",
        text,
        flags=re.IGNORECASE,
    )
    pulled = bool(re.search(
        r"Pulled\s+\[registry\]\s+" + re.escape(artifact_ref),
        text,
        flags=re.IGNORECASE,
    ))
    obtained = bool(re.search(
        r"artifact\s*\[?\s*obtained\s+from remote cache:\s*armbian-firmware-full\s+"
        + re.escape(original_hash) + r"\b",
        text,
        flags=re.IGNORECASE,
    ))
    manifest_digests = list(dict.fromkeys(re.findall(
        r"(?m)Digest:\s*sha256:([0-9a-f]{64})",
        text,
        flags=re.IGNORECASE,
    )))
    armbian_commit = pins["MI50_ARMBIAN_FIRMWARE_COMMIT"]
    linux_commit = pins["MI50_LINUX_FIRMWARE_COMMIT"]
    linux_ref_name = pins["MI50_LINUX_FIRMWARE_REF"].removeprefix("tag:")
    armbian_url = pins["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"].removesuffix(".git")
    linux_url = pins["MI50_LINUX_FIRMWARE_SOURCE_URL"].removesuffix(".git")

    checks = {
        "artifact_tag_format": tag_match is not None,
        "artifact_tag_matches_source_prefixes": bool(
            tag_match
            and tag_match.group("armbian") == armbian_commit[:4]
            and tag_match.group("linux") == linux_commit[:4]
            and framework_hash
            and tag_match.group("framework") == framework_hash[:4]
        ),
        "oras_manifest_reference": oras_refs == [artifact_ref],
        "remote_cache_manifest": (
            len(available_blocks) == 1 and artifact_ref in manifest_block
        ),
        "remote_cache_pull": pulled,
        "remote_cache_obtained": obtained,
        "manifest_source_revisions": (
            armbian_revision == armbian_commit
            and linux_revision == linux_commit
        ),
        "framework_bash_hash": bool(
            framework_hash and tag_match
            and framework_hash.startswith(tag_match.group("framework"))
        ),
        "immutable_source_selection": (
            f"ARMBIAN_FIRMWARE_BRANCH={pins['MI50_ARMBIAN_FIRMWARE_REF']}" in text
            and f"MAINLINE_FIRMWARE_BRANCH={pins['MI50_LINUX_FIRMWARE_REF']}" in text
            and armbian_url in text
            and linux_url in text
        ),
        "source_commit_resolution": (
            bool(re.search(
                r"SHA1 of commit\s+['\"]?" + re.escape(armbian_commit) + r"\b",
                text,
                flags=re.IGNORECASE,
            ))
            and bool(re.search(
                r"SHA1 of tag\s+" + re.escape(linux_ref_name) + r"\b[^\n]*"
                + re.escape(linux_commit),
                text,
                flags=re.IGNORECASE,
            ))
        ),
        "oci_manifest_digest": len(manifest_digests) == 1,
    }
    return {
        "valid": all(checks.values()),
        "checks": checks,
        "artifact_reference": artifact_ref,
        "artifact_original_hash": original_hash,
        "armbian_firmware_commit": armbian_revision,
        "linux_firmware_commit": linux_revision,
        "framework_bash_hash": framework_hash,
        "oci_manifest_digest": (
            f"sha256:{manifest_digests[0]}" if len(manifest_digests) == 1 else None
        ),
    }


def firmware_source_pin_evidence(
    pins: dict[str, str],
    provenance_mode: str,
    source_fetches: dict[str, Any],
    cache_evidence: dict[str, Any],
) -> dict[str, Any]:
    """Bind firmware refs and commits to fetched Git metadata or an OCI manifest.

    Armbian's normal console log may omit the peeled commit SHA because its
    "git" verbosity is suppressed. Local-source mode therefore relies on the
    exact FETCH_HEAD/object resolution and source-marker checks performed by
    find_firmware_git_source_from_fetch_log(), not on a redundant log substring.
    """
    if provenance_mode == "verified-remote-oci-cache":
        cache_checks = cache_evidence.get("checks", {})
        checks = {
            "remote_cache_manifest_valid": cache_evidence.get("valid") is True,
            "remote_cache_checks_present": isinstance(cache_checks, dict) and bool(cache_checks),
            "remote_cache_checks_pass": (
                isinstance(cache_checks, dict)
                and bool(cache_checks)
                and all(value is True for value in cache_checks.values())
            ),
        }
        return {
            "valid": all(checks.values()),
            "provenance_mode": provenance_mode,
            "checks": checks,
        }

    if provenance_mode != "local-fetched-git-source":
        return {
            "valid": False,
            "provenance_mode": provenance_mode,
            "checks": {"recognized_provenance_mode": False},
        }

    expected_sources = {
        "armbian_firmware": {
            "repository": pins["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"],
            "ref": pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
            "commit": pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
        },
        "linux_firmware": {
            "repository": pins["MI50_LINUX_FIRMWARE_SOURCE_URL"],
            "ref": pins["MI50_LINUX_FIRMWARE_REF"].removeprefix("tag:"),
            "commit": pins["MI50_LINUX_FIRMWARE_COMMIT"],
        },
    }

    def normalized_url(value: Any) -> str:
        if not isinstance(value, str):
            return ""
        return value.removesuffix(".git").rstrip("/")

    checks: dict[str, bool] = {
        "armbian_ref_matches_commit_pin": (
            pins["MI50_ARMBIAN_FIRMWARE_REF"]
            == f'commit:{pins["MI50_ARMBIAN_FIRMWARE_COMMIT"]}'
        ),
        "linux_firmware_ref_is_tag": pins["MI50_LINUX_FIRMWARE_REF"].startswith("tag:"),
    }
    for name, expected in expected_sources.items():
        actual = source_fetches.get(name, {})
        if not isinstance(actual, dict):
            actual = {}
        fetch_head = actual.get("fetch_head_match", {})
        if not isinstance(fetch_head, dict):
            fetch_head = {}
        expected_url = normalized_url(expected["repository"])
        checks[f"{name}_repository"] = (
            normalized_url(actual.get("repository")) == expected_url
        )
        checks[f"{name}_ref"] = actual.get("ref") == expected["ref"]
        checks[f"{name}_commit"] = actual.get("commit") == expected["commit"]
        checks[f"{name}_fetch_head_commit"] = (
            fetch_head.get("commit") == expected["commit"]
        )
        checks[f"{name}_fetch_head_url"] = (
            normalized_url(fetch_head.get("url")) == expected_url
        )
        checks[f"{name}_logged_fetch_url"] = (
            actual.get("logged_fetch_urls") == [expected_url]
        )

    return {
        "valid": bool(checks) and all(checks.values()),
        "provenance_mode": provenance_mode,
        "checks": checks,
    }


class Audit:
    def __init__(self, stage: str, repo_root: Path, build_root: Path, run_id: str):
        self.stage = stage
        self.repo_root = repo_root
        self.build_root = build_root
        self.run_id = run_id
        self.checks: list[dict[str, Any]] = []
        self.artifacts: list[dict[str, Any]] = []
        self.sources: dict[str, Any] = {}
        self.details: dict[str, Any] = {}        # Package inspection runs in a small Debian container. The host only
        # orchestrates Docker; it does not need dpkg/dpkg-deb installed.
        self.docker_image = os.environ.get("MI50_AUDIT_DOCKER_IMAGE", "debian:trixie")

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

    def git_at(self, path: Path, args: list[str]) -> subprocess.CompletedProcess[str]:
        # Armbian's Docker build creates source worktrees as root. Keep Git's
        # ownership exception scoped to this one invocation and exact path;
        # never modify the user's global safe.directory configuration.
        resolved = path.resolve()
        return self.command([
            "git", "-c", f"safe.directory={resolved}", "-C", str(resolved), *args
        ])

    def git_commit(self, path: Path) -> str:
        return self.git_at(path, ["rev-parse", "HEAD"]).stdout.strip()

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
        # Armbian's current package outputs are under output/. Older cached
        # layouts are retained as fallbacks for existing build trees.
        package_roots = (
            self.build_root / "output/packages-hashed",
            self.build_root / "output/debs",
            self.build_root / "cache/packages-hashed",
        )
        matches: list[Path] = []
        searched: list[str] = []
        for package_root in package_roots:
            if not package_root.is_dir():
                continue
            searched.append(str(package_root))
            matches.extend(
                path for path in package_root.rglob(pattern) if path.is_file()
            )
        if not matches:
            raise FileNotFoundError(
                f"No package matching {pattern!r}; searched: "
                + ", ".join(searched or map(str, package_roots))
            )
        matches.sort(key=lambda path: (path.stat().st_mtime_ns, str(path)))
        return matches[-1]

    def dpkg_deb(
        self, mount_root: Path, args: list[str | Path]
    ) -> subprocess.CompletedProcess[str]:
        root = mount_root.resolve()
        translated: list[str] = []
        external_mounts: dict[Path, str] = {}
        for arg in args:
            if isinstance(arg, Path):
                resolved = arg.resolve()
                try:
                    relative = resolved.relative_to(root)
                    translated.append(
                        "/audit" if str(relative) == "." else f"/audit/{relative.as_posix()}"
                    )
                    continue
                except ValueError:
                    # A built .deb can live under output/debs while extraction
                    # goes to a fresh temporary directory. Mount only its
                    # parent directory read-only rather than the whole build.
                    if not resolved.is_file():
                        raise ValueError(
                            f"Package inspection input is outside its Docker bind mount: {resolved}"
                        )
                    parent = resolved.parent
                    if parent not in external_mounts:
                        external_mounts[parent] = f"/package{len(external_mounts)}"
                    translated.append(
                        f"{external_mounts[parent]}/{resolved.name}"
                    )
            else:
                translated.append(arg)

        self.details.setdefault("package_inspection", {
            "runtime": "docker",
            "image": self.docker_image,
            "tool": "dpkg-deb",
            "host_package_tools_required": False,
        })
        docker_args = [
            "docker", "run", "--rm", "--network", "none",
            "--user", f"{os.getuid()}:{os.getgid()}",
            "--mount", f"type=bind,src={root},dst=/audit",
        ]
        for parent, destination in external_mounts.items():
            docker_args.extend([
                "--mount", f"type=bind,src={parent},dst={destination},readonly"
            ])
        docker_args.extend([
            "--workdir", "/audit", self.docker_image, "dpkg-deb", *translated
        ])
        return self.command(docker_args)

    def unpack_deb(self, package: Path, target: Path, mount_root: Path) -> None:
        self.dpkg_deb(mount_root, ["-x", package, target])

    def find_git_source(
        self,
        repository: str,
        expected_commit: str,
        *,
        require_head: bool = True,
        allow_armbian_worktree: bool = False,
        expected_checkout: Path | None = None,
    ) -> Path:
        source_root = self.build_root / "cache/sources"
        preferred_checkout = expected_checkout.resolve() if expected_checkout is not None else None
        matches: list[Path] = []
        expected_url = repository.removesuffix(".git").rstrip("/")
        git_markers = sorted(source_root.rglob(".git")) if source_root.is_dir() else []
        candidates = sorted({marker.parent for marker in git_markers})
        bare_cache = (self.build_root / "cache/git-bare").resolve()

        for candidate in candidates:
            if candidate.is_symlink() or not candidate.is_dir():
                continue
            if preferred_checkout is not None and candidate.resolve() != preferred_checkout:
                continue
            try:
                actual_head = self.git_commit(candidate)
                if require_head and actual_head != expected_commit:
                    continue

                remote_result = subprocess.run(
                    [
                        "git", "-c", f"safe.directory={candidate.resolve()}",
                        "-C", str(candidate.resolve()), "remote", "get-url", "origin",
                    ],
                    check=False, text=True, errors="replace",
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                remote = remote_result.stdout.strip() if remote_result.returncode == 0 else ""
                actual_url = remote.removesuffix(".git").rstrip("/")
                if actual_url == expected_url:
                    if not require_head:
                        # Armbian may fetch a pinned object without checking it
                        # out (do_checkout=no); prove that exact commit exists.
                        self.git_at(candidate, [
                            "cat-file", "-e", f"{expected_commit}^{{commit}}"
                        ])
                    matches.append(candidate)
                    continue

                # Armbian's kernel/U-Boot cache uses linked worktrees backed by
                # cache/git-bare. Those worktrees can have no origin remote:
                # fetch_from_repo() fetches directly from the pinned URL. The
                # URL/ref therefore must be corroborated by the stage log or
                # package metadata in addition to this exact worktree HEAD.
                if (
                    not allow_armbian_worktree
                    or not (candidate / ".git").is_file()
                    or actual_head != expected_commit
                ):
                    continue
                common_dir_text = self.git_at(
                    candidate, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
                ).stdout.strip()
                common_dir = Path(common_dir_text).resolve()
                if common_dir == bare_cache or bare_cache not in common_dir.parents:
                    continue
                matches.append(candidate)
                self.details.setdefault("armbian_linked_worktrees", []).append({
                    "repository": repository,
                    "commit": actual_head,
                    "checkout": str(candidate.resolve()),
                    "git_common_dir": str(common_dir),
                    "remote_url": remote or None,
                    "source_url_ref_evidence": "stage build log or package metadata",
                })
            except (OSError, subprocess.CalledProcessError, ValueError):
                continue

        if len(matches) != 1:
            raise FileNotFoundError(
                f"Expected exactly one checkout for {repository}@{expected_commit}, found: "
                + ", ".join(str(path) for path in matches)
            )
        return matches[0]

    def armbian_uboot_checkout_from_command_log(
        self, command_log: Path, expected_commit: str
    ) -> Path:
        if command_log.is_symlink() or not command_log.is_file():
            self.check(
                "u-boot-build-source-selection",
                False,
                "Raw Armbian command log identifies the U-Boot checkout used for compilation",
                command_log=str(command_log),
            )
            raise FileNotFoundError(f"U-Boot command log is missing or symlinked: {command_log}")

        log_text = command_log.read_text(encoding="utf-8", errors="replace")
        source_dirs = {
            match.group(0)
            for line in log_text.splitlines()
            if "BOOTSOURCEDIR" in line
            for match in re.finditer(r"u-boot-worktree/[A-Za-z0-9._/-]+", line)
        }
        compiled_dirs = {
            match.group(1)
            for line in log_text.splitlines()
            if "Compiling u-boot" in line
            for match in re.finditer(
                r"/armbian/cache/sources/(u-boot-worktree/[A-Za-z0-9._/-]+)", line
            )
        }
        if len(source_dirs) != 1 or compiled_dirs != source_dirs:
            self.check(
                "u-boot-build-source-selection",
                False,
                "Raw Armbian command log unambiguously binds BOOTSOURCEDIR to the U-Boot compile path",
                bootsourcedir_candidates=sorted(source_dirs),
                compile_path_candidates=sorted(compiled_dirs),
                command_log=str(command_log),
            )
            raise ValueError(
                "Armbian command log does not identify one matching BOOTSOURCEDIR and Compiling u-boot path"
            )

        relative_text = next(iter(source_dirs))
        relative = Path(relative_text)
        if (
            relative.is_absolute()
            or ".." in relative.parts
            or not relative.parts
            or relative.parts[0] != "u-boot-worktree"
        ):
            raise ValueError(f"Unsafe or unexpected Armbian U-Boot worktree path: {relative_text}")

        source_root = (self.build_root / "cache/sources").resolve()
        unresolved_checkout = source_root / relative
        if unresolved_checkout.is_symlink():
            raise ValueError(f"Armbian-selected U-Boot worktree is a symlink: {unresolved_checkout}")
        checkout = unresolved_checkout.resolve()
        if source_root not in checkout.parents or not checkout.is_dir() or not (checkout / ".git").is_file():
            raise FileNotFoundError(
                f"Armbian-selected U-Boot worktree is missing or outside cache/sources: {checkout}"
            )

        actual_head = self.git_commit(checkout)
        self.check(
            "u-boot-build-source-head",
            actual_head == expected_commit,
            "Armbian-selected U-Boot worktree HEAD matches the immutable Radxa pin",
            expected=expected_commit,
            actual=actual_head,
            checkout=str(checkout),
        )
        if actual_head != expected_commit:
            raise ValueError(
                f"Armbian-selected U-Boot checkout HEAD mismatch: expected {expected_commit}, found {actual_head}"
            )

        container_path = f"/armbian/cache/sources/{relative.as_posix()}"
        self.check(
            "u-boot-build-source-selection",
            True,
            "Raw Armbian command log binds BOOTSOURCEDIR to the U-Boot compile path",
            selected_relative_path=relative.as_posix(),
            selected_container_path=container_path,
            selected_host_checkout=str(checkout),
            command_log=str(command_log),
        )
        self.details["command_log_path"] = str(command_log.resolve())
        self.details["command_log_sha256"] = self.sha256(command_log)
        self.details["u_boot_source_selection"] = {
            "bootsourcedir": relative.as_posix(),
            "container_compile_path": container_path,
            "host_checkout": str(checkout),
            "head": actual_head,
        }
        return checkout

    def armbian_rkbin_checkout_from_command_log(
        self, command_log: Path, expected_commit: str, expected_repository: str
    ) -> Path:
        # Unlike kernel and U-Boot, this pinned Armbian framework keeps
        # rkbin-tools as a normal checkout (a .git directory) without an origin
        # remote. Bind that one canonical cache path to Armbian's raw fetch and
        # install messages instead of weakening generic source discovery.
        source_root = (self.build_root / "cache/sources").resolve()
        unresolved_checkout = self.build_root / "cache/sources/rkbin-tools"
        if unresolved_checkout.is_symlink():
            raise ValueError(f"Armbian rkbin-tools checkout is a symlink: {unresolved_checkout}")
        checkout = unresolved_checkout.resolve()
        if (
            source_root not in checkout.parents
            or checkout != source_root / "rkbin-tools"
            or not checkout.is_dir()
        ):
            raise FileNotFoundError(
                f"Canonical Armbian rkbin-tools checkout is missing or outside cache/sources: {checkout}"
            )

        git_marker = checkout / ".git"
        if git_marker.is_symlink() or not git_marker.is_dir():
            raise ValueError(
                f"Expected rkbin-tools to be a standalone Git checkout with a .git directory: {git_marker}"
            )

        actual_head = self.git_commit(checkout)
        self.check(
            "rkbin-build-source-head",
            actual_head == expected_commit,
            "Canonical Armbian rkbin-tools checkout HEAD matches the immutable commit pin",
            expected=expected_commit,
            actual=actual_head,
            checkout=str(checkout),
        )
        if actual_head != expected_commit:
            raise ValueError(
                f"Armbian rkbin-tools HEAD mismatch: expected {expected_commit}, found {actual_head}"
            )

        common_dir = Path(self.git_at(
            checkout, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ).stdout.strip()).resolve()
        common_dir_ok = common_dir == git_marker.resolve()
        self.check(
            "rkbin-source-checkout-layout",
            common_dir_ok,
            "Armbian rkbin-tools uses its own in-tree Git database, not an unbound external worktree",
            checkout=str(checkout),
            git_common_dir=str(common_dir),
            expected_git_dir=str(git_marker.resolve()),
        )
        if not common_dir_ok:
            raise ValueError(
                f"rkbin-tools Git common directory is not its canonical .git directory: {common_dir}"
            )

        commit_marker = checkout / ".commit_id"
        if commit_marker.is_symlink() or not commit_marker.is_file():
            raise FileNotFoundError(
                f"Armbian rkbin-tools commit marker is missing or symlinked: {commit_marker}"
            )
        installed_commit = commit_marker.read_text(encoding="utf-8").strip()
        marker_ok = installed_commit == expected_commit
        self.check(
            "rkbin-tool-installed-commit",
            marker_ok,
            "Rockchip host tooling was installed from the pinned rkbin commit",
            expected=expected_commit,
            actual=installed_commit,
            marker=str(commit_marker),
        )
        if not marker_ok:
            raise ValueError(
                f"Armbian rkbin-tools .commit_id mismatch: expected {expected_commit}, found {installed_commit}"
            )

        patch_path = self.repo_root / "armbian/patches/0002-armbian-rkbin-explicit-commit-ref.patch"
        patch_text = patch_path.read_text(encoding="utf-8") if patch_path.is_file() else ""
        default_url = expected_repository.removesuffix(".git").rstrip("/")
        expected_fetch = (
            f'fetch_from_repo "${{RKBIN_GIT_URL:-"{default_url}"}}" '
            '"rkbin-tools" "${rkbin_git_ref}"'
        )
        source_contract_ok = (
            'local rkbin_git_ref="${RKBIN_GIT_REF:-}"' in patch_text
            and expected_fetch in patch_text
        )
        self.check(
            "rkbin-source-url-contract",
            source_contract_ok,
            "The committed Armbian rkbin patch preserves the pinned repository default and explicit-ref fetch",
            expected_repository=expected_repository,
            expected_patch_line=expected_fetch,
            patch=str(patch_path),
        )
        if not source_contract_ok:
            raise ValueError(
                "Committed Armbian rkbin patch does not preserve the pinned repository URL and ref contract"
            )

        if command_log.is_symlink() or not command_log.is_file():
            raise FileNotFoundError(f"Raw Armbian command log is missing or symlinked: {command_log}")
        raw_log_text = command_log.read_text(encoding="utf-8", errors="replace")
        # Parse a color-free copy; the original file remains untouched for hashing/attestation.
        log_text = strip_ansi_csi(raw_log_text)
        selected_commits = re.findall(
            r"Getting sources from Git\s*\[\s*rkbin-tools\s+([0-9a-f]{40})\s*\]",
            log_text,
            flags=re.IGNORECASE,
        )
        checked_out_commits = re.findall(
            r"Git commit/sha1 already checked out\s*\[\s*rkbin-tools\s+commit:([0-9a-f]{40})\s*\]",
            log_text,
            flags=re.IGNORECASE,
        )
        install_logged = bool(re.search(
            r"Installing\s*\[\s*rkbin-tools\s*\]",
            log_text,
            flags=re.IGNORECASE,
        ))
        selection_ok = (
            selected_commits == [expected_commit]
            and checked_out_commits == [expected_commit]
            and install_logged
        )
        self.check(
            "rkbin-build-source-selection",
            selection_ok,
            "Raw Armbian command log binds rkbin-tools fetch, exact commit checkout, and host-tool installation",
            expected_commit=expected_commit,
            selected_commits=selected_commits,
            checked_out_commits=checked_out_commits,
            install_logged=install_logged,
            command_log=str(command_log),
        )
        if not selection_ok:
            raise ValueError(
                "Armbian command log does not uniquely bind rkbin-tools to the pinned commit and installation"
            )

        self.details["rkbin_source_selection"] = {
            "repository": expected_repository,
            "ref": f"commit:{expected_commit}",
            "checkout": str(checkout),
            "git_common_dir": str(common_dir),
            "head": actual_head,
            "selected_commits": selected_commits,
            "checked_out_commits": checked_out_commits,
            "install_logged": install_logged,
            "source_url_basis": "pinned Armbian framework plus committed rkbin-tools extension patch",
        }
        return checkout


    def find_firmware_git_source_from_fetch_log(
        self,
        command_log: Path,
        *,
        source_name: str,
        repository: str,
        ref_name: str,
        expected_commit: str,
        require_head: bool,
    ) -> tuple[Path, dict[str, Any]]:
        """Bind Armbian's direct-URL firmware fetch to its canonical local Git cache.

        The pinned Armbian framework does not add an origin remote when it
        calls fetch_from_repo(). The full firmware recipe also deliberately
        fetches armbian-firmware with do_checkout=no, so the selected commit
        must be verified as an object rather than as HEAD.
        """
        if source_name not in {"armbian-firmware-git", "linux-firmware-git"}:
            raise ValueError(f"Unexpected firmware source directory: {source_name!r}")
        if command_log.is_symlink() or not command_log.is_file():
            raise FileNotFoundError(f"Firmware command log is missing or symlinked: {command_log}")

        source_root = self.build_root / "cache/sources"
        if source_root.is_symlink() or not source_root.is_dir():
            raise FileNotFoundError(f"Armbian source cache is missing or symlinked: {source_root}")
        unresolved = source_root / source_name
        if unresolved.is_symlink():
            raise ValueError(f"Firmware Git source directory is a symlink: {unresolved}")
        checkout = unresolved.resolve()
        if checkout.parent != source_root.resolve() or not checkout.is_dir():
            raise FileNotFoundError(
                f"Firmware Git source directory is missing or outside cache/sources: {checkout}"
            )

        git_dir = checkout / ".git"
        if git_dir.is_symlink() or not git_dir.is_dir():
            raise ValueError(f"Expected a standalone firmware Git repository at {git_dir}")
        top_level = Path(self.git_at(checkout, ["rev-parse", "--show-toplevel"]).stdout.strip()).resolve()
        common_dir = Path(self.git_at(
            checkout, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ).stdout.strip()).resolve()
        if top_level != checkout or common_dir != git_dir.resolve():
            raise ValueError(
                f"Firmware source is not a standalone Git checkout: top={top_level}, common={common_dir}"
            )

        self.git_at(checkout, ["cat-file", "-e", f"{expected_commit}^{{commit}}"])
        head_result = subprocess.run(
            [
                "git", "-c", f"safe.directory={checkout}",
                "-C", str(checkout), "rev-parse", "HEAD",
            ],
            check=False, text=True, errors="replace",
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        actual_head = head_result.stdout.strip() if head_result.returncode == 0 else None
        if require_head and actual_head != expected_commit:
            raise ValueError(
                f"{source_name} HEAD mismatch: expected {expected_commit}, found {actual_head}"
            )
        if require_head:
            worktree_status = self.git_at(
                checkout, ["status", "--porcelain", "--untracked-files=normal"]
            ).stdout
            if worktree_status.strip():
                raise ValueError(f"{source_name} worktree is not clean: {worktree_status.strip()}")

        def normalized_url(value: str) -> str:
            return value.strip().removesuffix(".git").rstrip("/")

        expected_url = normalized_url(repository)
        remote_names = self.git_at(checkout, ["remote"]).stdout.splitlines()
        configured_remotes: dict[str, str] = {}
        for remote_name in remote_names:
            remote_url = self.git_at(
                checkout, ["config", "--get", f"remote.{remote_name}.url"]
            ).stdout.strip()
            configured_remotes[remote_name] = remote_url
            if normalized_url(remote_url) != expected_url:
                raise ValueError(
                    f"{source_name} has an unexpected configured remote {remote_name!r}: {remote_url}"
                )

        fetch_head = git_dir / "FETCH_HEAD"
        if fetch_head.is_symlink() or not fetch_head.is_file():
            raise FileNotFoundError(f"{source_name} FETCH_HEAD is missing or symlinked: {fetch_head}")
        fetch_matches: list[dict[str, str]] = []
        for raw_line in fetch_head.read_text(encoding="utf-8", errors="replace").splitlines():
            fields = raw_line.split("\t")
            if not fields or not re.fullmatch(r"[0-9a-f]{40}", fields[0]):
                continue
            description = fields[-1]
            url_match = re.search(r"\bof\s+(https?://\S+)$", description)
            if url_match is None or normalized_url(url_match.group(1)) != expected_url:
                continue
            try:
                resolved_commit = self.git_at(
                    checkout, ["rev-parse", f"{fields[0]}^{{commit}}"]
                ).stdout.strip()
            except subprocess.CalledProcessError:
                continue
            if resolved_commit == expected_commit:
                fetch_matches.append({
                    "object": fields[0],
                    "commit": resolved_commit,
                    "description": description,
                    "url": url_match.group(1),
                })
        if len(fetch_matches) != 1:
            raise ValueError(
                f"{source_name} FETCH_HEAD does not uniquely bind {expected_commit} to {repository}"
            )

        log_text = strip_ansi_csi(command_log.read_text(encoding="utf-8", errors="replace"))
        lines = log_text.splitlines()
        source_marker = re.compile(
            r"Getting sources from Git\s*\[\s*"
            + re.escape(source_name) + r"\s+" + re.escape(ref_name) + r"\s*\]",
            flags=re.IGNORECASE,
        )
        source_starts = [index for index, line in enumerate(lines) if source_marker.search(line)]
        if len(source_starts) != 1:
            raise ValueError(
                f"{source_name} command log must identify exactly one fetch for ref {ref_name}"
            )
        start = source_starts[0]
        end = next(
            (
                index for index in range(start + 1, len(lines))
                if re.search(r"Getting sources from Git\s*\[", lines[index], flags=re.IGNORECASE)
            ),
            len(lines),
        )
        source_block = "\n".join(lines[start:end])
        # Armbian emits "Fetched revision" through display_alert at the
        # "git" verbosity level. The pinned framework suppresses that level
        # from command.log unless SHOW_GIT=yes, so its absence is normal.
        # FETCH_HEAD and the Git object DB above independently bind the exact
        # commit and canonical repository URL. If the optional verbose line
        # is present, reject it only when it contradicts that evidence.
        fetched_revisions = re.findall(
            r"Fetched revision:\s*fetched_revision:\s*([0-9a-f]{40})",
            source_block,
            flags=re.IGNORECASE,
        )
        if fetched_revisions and fetched_revisions != [expected_commit]:
            raise ValueError(
                f"{source_name} command log contradicts FETCH_HEAD commit {expected_commit}: {fetched_revisions}"
            )
        logged_urls = {
            normalized_url(match)
            for line in lines[start:end]
            for match in re.findall(r"\bFrom\s+(https?://\S+)", line, flags=re.IGNORECASE)
        }
        if logged_urls and logged_urls != {expected_url}:
            raise ValueError(
                f"{source_name} command log names an unexpected fetch URL: {sorted(logged_urls)}"
            )
        if source_name == "armbian-firmware-git" and not re.search(
            r"Skipping checkout\s*\[\s*armbian-firmware-git\s+"
            + re.escape(ref_name) + r"\b",
            source_block,
            flags=re.IGNORECASE,
        ):
            raise ValueError(
                "Armbian firmware fetch did not record the pinned framework's expected do_checkout=no behavior"
            )

        tree = self.git_at(checkout, ["rev-parse", f"{expected_commit}^{{tree}}"]).stdout.strip()
        evidence = {
            "repository": repository,
            "ref": ref_name,
            "commit": expected_commit,
            "tree": tree,
            "source_directory": str(checkout),
            "git_common_dir": str(common_dir),
            "head": actual_head,
            "require_head": require_head,
            "configured_remotes": configured_remotes,
            "fetch_head": str(fetch_head),
            "fetch_head_match": fetch_matches[0],
            "logged_fetch_urls": sorted(logged_urls),
        }
        return checkout, evidence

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

    def verify_armbian_firmware_cli_pin(
        self, pins: dict[str, str], build_log: Path
    ) -> None:
        log_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        expected = pins["MI50_ARMBIAN_FIRMWARE_REF"]
        self.check(
            "rk3588-armbian-firmware-cli-source-pin",
            "ARMBIAN_FIRMWARE_BRANCH" in log_text and expected in log_text,
            "Armbian's readonly firmware branch is supplied through an early compile.sh CLI parameter",
            expected=expected,
            log=str(build_log),
        )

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
            "rk3588-u-boot-source-url-pin": f'declare -g BOOTSOURCE="{pins["MI50_UBOOT_SOURCE_URL"]}"',
            "rk3588-u-boot-post-family-hook": "function post_family_config__900_mi50_restore_pinned_radxa_uboot()",
            "rk3588-u-boot-spl-blobs-scenario": 'declare -g BOOT_SCENARIO="spl-blobs"',
            "rk3588-u-boot-core-postprocess-snapshot": 'MI50_RK3588_CORE_UBOOT_CUSTOM_POSTPROCESS="$(declare -f uboot_custom_postprocess)"',
            "rk3588-u-boot-core-platform-writer-snapshot": 'MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM="$(declare -f write_uboot_platform)"',
            "rk3588-u-boot-core-mtd-writer-snapshot": 'MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM_MTD="$(declare -f write_uboot_platform_mtd)"',
            "rk3588-u-boot-core-hook-restore-helper": "function mi50_restore_rk3588_core_uboot_hooks()",
            "rk3588-u-boot-core-postprocess-restore": 'eval "$MI50_RK3588_CORE_UBOOT_CUSTOM_POSTPROCESS"',
            "rk3588-u-boot-core-platform-writer-restore": 'eval "$MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM"',
            "rk3588-u-boot-core-mtd-writer-restore": 'eval "$MI50_RK3588_CORE_WRITE_UBOOT_PLATFORM_MTD"',
            "rk3588-rkbin-source-pin": f'declare -g RKBIN_GIT_REF="{pins["MI50_RKBIN_REF"]}"',
            "rk3588-linux-firmware-source-pin": f'declare -g MAINLINE_FIRMWARE_BRANCH="{pins["MI50_LINUX_FIRMWARE_REF"]}"',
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
            "bl31_blob": pins[RK3588_BL31_BLOB_KEY],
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
                     build_log: Path, command_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        self.verify_armbian_firmware_cli_pin(pins, build_log)
        kernel_source = self.find_git_source(
            pins["MI50_KERNEL_SOURCE_URL"],
            pins["MI50_KERNEL_SOURCE_COMMIT"],
            allow_armbian_worktree=True,
        )
        actual_kernel_commit = self.git_commit(kernel_source)
        self.sources["kernel"]["checkout"] = str(kernel_source)
        self.check(
            "kernel-source-checkout",
            actual_kernel_commit == pins["MI50_KERNEL_SOURCE_COMMIT"],
            "Kernel source checkout matches the immutable Linux pin",
            expected=pins["MI50_KERNEL_SOURCE_COMMIT"],
            actual=actual_kernel_commit,
            path=str(kernel_source),
        )

        # Armbian may fetch the stable tree through its mirror resolver and
        # does not preserve an origin remote in the shared bare cache. Bind the
        # canonical URL to the pinned framework's actual default selection,
        # the family commit ref, and the checked-out commit instead of looking
        # for a URL string that Armbian does not emit in its console log.
        family_path = self.build_root / "userpatches/config/sources/families/rockchip-rk3588.conf"
        common_path = self.build_root / "config/sources/common.conf"
        main_config_path = self.build_root / "lib/functions/configuration/main-config.sh"
        family_text = family_path.read_text(encoding="utf-8", errors="replace") if family_path.is_file() else ""
        common_text = common_path.read_text(encoding="utf-8", errors="replace") if common_path.is_file() else ""
        main_config_text = main_config_path.read_text(encoding="utf-8", errors="replace") if main_config_path.is_file() else ""
        kernel_branch_marker = f'declare -g KERNELBRANCH="commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}"'
        source_fallback_marker = 'KERNELSOURCE="${MAINLINE_KERNEL_SOURCE}"'
        source_url_marker = (
            "declare -g -r MAINLINE_KERNEL_SOURCE='"
            + pins["MI50_KERNEL_SOURCE_URL"]
            + "'"
        )
        source_selection_ok = (
            kernel_branch_marker in family_text
            and "KERNELSOURCE" not in family_text
            and source_fallback_marker in common_text
            and source_url_marker in main_config_text
        )
        self.check(
            "kernel-source-framework-selection",
            source_selection_ok,
            "Pinned Armbian framework resolves the configured RK3588 kernel branch to the pinned stable-tree URL",
            expected_url=pins["MI50_KERNEL_SOURCE_URL"],
            expected_branch=f'commit:{pins["MI50_KERNEL_SOURCE_COMMIT"]}',
            family_config=str(family_path),
            common_config=str(common_path),
            main_config=str(main_config_path),
        )

        source_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        command_text = command_log.read_text(encoding="utf-8", errors="replace") if command_log.is_file() else ""
        self.check(
            "kernel-build-log",
            bool(source_text),
            "Armbian kernel build log was retained",
            log=str(build_log),
        )
        self.check(
            "kernel-command-log",
            bool(command_text),
            "Raw component command log was retained for patch/build evidence",
            log=str(command_log),
        )

        patch_name = "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts"
        patch_filename = f"{patch_name}.patch"
        # The canonical patch is tracked at the repository root. Armbian
        # stages a byte-identical copy into its kernel archive before building.
        source_patch_path = self.repo_root / "patches" / patch_filename
        staged_patch_root = self.build_root / "userpatches/kernel/archive"
        staged_patch_paths = sorted(
            path for path in staged_patch_root.rglob(patch_filename) if path.is_file()
        ) if staged_patch_root.is_dir() else []
        staged_patch_path = staged_patch_paths[0] if len(staged_patch_paths) == 1 else None
        source_patch_sha256 = (
            self.sha256(source_patch_path) if source_patch_path.is_file() else None
        )
        staged_patch_sha256 = (
            self.sha256(staged_patch_path) if staged_patch_path is not None else None
        )
        source_matches_staged = (
            source_patch_sha256 is not None
            and staged_patch_sha256 is not None
            and source_patch_sha256 == staged_patch_sha256
        )
        try:
            if not source_patch_path.is_file():
                raise FileNotFoundError(f"Canonical repository patch is missing: {source_patch_path}")
            if len(staged_patch_paths) != 1:
                raise FileNotFoundError(
                    "Expected exactly one staged Armbian patch; found: "
                    + ", ".join(str(path) for path in staged_patch_paths)
                )
            if not source_matches_staged:
                raise ValueError(
                    "Staged Armbian GTT patch does not match the committed repository patch"
                )
            self.git_at(
                kernel_source,
                ["apply", "--reverse", "--check", str(staged_patch_path)],
            )
            reverse_check_ok = True
            patch_error = None
        except (OSError, subprocess.CalledProcessError, ValueError) as exc:
            reverse_check_ok = False
            patch_error = str(exc)
        gtt_source_path = kernel_source / "drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c"
        gtt_source_text = (
            gtt_source_path.read_text(encoding="utf-8", errors="replace")
            if gtt_source_path.is_file() else ""
        )
        gtt_source_markers_present = (
            "#include <linux/dma-map-ops.h>" in gtt_source_text
            and "if (caching == ttm_cached && !dev_is_dma_coherent(adev->dev))" in gtt_source_text
            and "caching = ttm_write_combined;" in gtt_source_text
        )
        patch_is_applied = source_matches_staged and reverse_check_ok and gtt_source_markers_present
        self.check(
            "gtt-patch-applied-to-kernel-source",
            patch_is_applied,
            "The canonical/staged GTT patch hashes match, reverse-check succeeds, and the non-coherent write-combined logic is present in final kernel source",
            source_patch=str(source_patch_path),
            staged_patch=str(staged_patch_path) if staged_patch_path is not None else None,
            staged_patch_candidates=[str(path) for path in staged_patch_paths],
            source_patch_sha256=source_patch_sha256,
            staged_patch_sha256=staged_patch_sha256,
            source_matches_staged=source_matches_staged,
            reverse_check_ok=reverse_check_ok,
            reverse_check_error=patch_error,
        )
        self.check(
            "gtt-patch-in-log",
            patch_name in command_text,
            "Armbian's raw component log records application of the MI50 non-coherent GTT patch",
            patch=patch_name,
            log=str(command_log),
        )
        self.check(
            "amdgpu-ttm-compile-in-log",
            "amdgpu_ttm.o" in command_text,
            "Armbian's raw component log records compilation of the patched AMDGPU TTM object",
            object="drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.o",
            log=str(command_log),
        )

        diagnostic_patch_name = "0002-amdgpu-log-vega20-sriov-detection"
        diagnostic_patch_filename = f"{diagnostic_patch_name}.patch"
        diagnostic_source_patch = self.repo_root / "patches" / diagnostic_patch_filename
        diagnostic_staged_paths = sorted(
            path for path in staged_patch_root.rglob(diagnostic_patch_filename) if path.is_file()
        ) if staged_patch_root.is_dir() else []
        diagnostic_staged_patch = diagnostic_staged_paths[0] if len(diagnostic_staged_paths) == 1 else None
        diagnostic_source_sha256 = (
            self.sha256(diagnostic_source_patch) if diagnostic_source_patch.is_file() else None
        )
        diagnostic_staged_sha256 = (
            self.sha256(diagnostic_staged_patch) if diagnostic_staged_patch is not None else None
        )
        diagnostic_source_matches_staged = (
            diagnostic_source_sha256 is not None
            and diagnostic_staged_sha256 is not None
            and diagnostic_source_sha256 == diagnostic_staged_sha256
        )
        virt_source_path = kernel_source / "drivers/gpu/drm/amd/amdgpu/amdgpu_virt.c"
        device_source_path = kernel_source / "drivers/gpu/drm/amd/amdgpu/amdgpu_device.c"
        virt_source_text = (
            virt_source_path.read_text(encoding="utf-8", errors="replace")
            if virt_source_path.is_file() else ""
        )
        device_source_text = (
            device_source_path.read_text(encoding="utf-8", errors="replace")
            if device_source_path.is_file() else ""
        )
        virt_object_path = kernel_source / "drivers/gpu/drm/amd/amdgpu/amdgpu_virt.o"
        device_object_path = kernel_source / "drivers/gpu/drm/amd/amdgpu/amdgpu_device.o"
        virt_object_rebuilt = object_is_newer_than_source(virt_object_path, virt_source_path)
        device_object_rebuilt = object_is_newer_than_source(device_object_path, device_source_path)
        diagnostic_source_evidence = vega20_diagnostic_source_evidence(
            virt_source_text, device_source_text
        )
        diagnostic_source_is_instrumented = all(diagnostic_source_evidence.values())
        self.check(
            "vega20-sriov-diagnostic-patch-applied-to-kernel-source",
            diagnostic_source_matches_staged and diagnostic_source_is_instrumented,
            "The canonical Vega20 diagnostic patch matches its staged SHA-256 and all expected VF/BAR/MCBP additions remain in the final patched Linux source",
            source_patch=str(diagnostic_source_patch),
            staged_patch=str(diagnostic_staged_patch) if diagnostic_staged_patch is not None else None,
            staged_patch_candidates=[str(path) for path in diagnostic_staged_paths],
            source_patch_sha256=diagnostic_source_sha256,
            staged_patch_sha256=diagnostic_staged_sha256,
            source_matches_staged=diagnostic_source_matches_staged,
            final_source_evidence=diagnostic_source_evidence,
            virt_source=str(virt_source_path),
            device_source=str(device_source_path),
        )
        self.check(
            "vega20-sriov-diagnostic-patch-in-log",
            diagnostic_patch_name in command_text,
            "Armbian's raw component log records application of the diagnostic-only Vega20 VF/MCBP kernel patch",
            patch=diagnostic_patch_name,
            log=str(command_log),
        )
        self.check(
            "vega20-sriov-diagnostic-objects-in-log",
            (
                "amdgpu_virt.o" in command_text
                and "amdgpu_device.o" in command_text
                and virt_object_rebuilt
                and device_object_rebuilt
            ),
            "Armbian's raw component log records compilation of both Vega20 diagnostic objects, and both object files postdate their patched sources",
            objects=[
                {
                    "path": str(virt_object_path),
                    "compile_marker": "amdgpu_virt.o" in command_text,
                    "newer_than_patched_source": virt_object_rebuilt,
                    "object_mtime_ns": virt_object_path.stat().st_mtime_ns if virt_object_path.is_file() and not virt_object_path.is_symlink() else None,
                    "source_mtime_ns": virt_source_path.stat().st_mtime_ns if virt_source_path.is_file() and not virt_source_path.is_symlink() else None,
                },
                {
                    "path": str(device_object_path),
                    "compile_marker": "amdgpu_device.o" in command_text,
                    "newer_than_patched_source": device_object_rebuilt,
                    "object_mtime_ns": device_object_path.stat().st_mtime_ns if device_object_path.is_file() and not device_object_path.is_symlink() else None,
                    "source_mtime_ns": device_source_path.stat().st_mtime_ns if device_source_path.is_file() and not device_source_path.is_symlink() else None,
                },
            ],
            log=str(command_log),
        )

        artifact = self.latest_package("kernel-rockchip64-current_*.tar")
        self.record_artifact(artifact, "kernel-deb-tar")
        build_start_marker = build_log.parent / "build-start.marker"
        artifact_is_fresh = artifact_is_newer_than_marker(artifact, build_start_marker)
        self.check(
            "kernel-artifact-built-after-stage-start",
            artifact_is_fresh,
            "Kernel package artifact was materialized after this stage started; stale pre-build cache artifacts are rejected",
            artifact_path=str(artifact),
            artifact_mtime_ns=artifact.stat().st_mtime_ns if artifact.is_file() and not artifact.is_symlink() else None,
            build_start_marker=str(build_start_marker),
            build_start_mtime_ns=build_start_marker.stat().st_mtime_ns if build_start_marker.is_file() and not build_start_marker.is_symlink() else None,
        )
        with tempfile.TemporaryDirectory(prefix="mi50-kernel-audit-") as tmp:
            extracted = Path(tmp)
            debs = self.package_tar_members(artifact, extracted)
            image_debs = [p for p in debs if p.name.startswith(KERNEL_PACKAGE + "_")]
            self.check(
                "kernel-image-deb",
                len(image_debs) == 1,
                "Kernel artifact contains exactly one linux-image package",
                packages=[p.name for p in image_debs],
            )
            if not image_debs:
                return
            pkg = image_debs[0]
            control = self.dpkg_deb(
                extracted, ["-f", pkg, "Package", "Version", "Architecture"]
            ).stdout
            self.details["kernel_package_control"] = control.strip()
            package_root = extracted / "kernel-image"
            self.unpack_deb(pkg, package_root, extracted)
            configs = sorted(package_root.glob("boot/config-*"))
            self.check(
                "kernel-config-installed",
                bool(configs),
                "Kernel image package contains its exact build configuration",
                config_paths=[str(p.relative_to(package_root)) for p in configs],
            )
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
                    self.check(
                        f"kernel-config-{option.lower()}",
                        actual == expected,
                        f"{option} is built as {expected}",
                        expected=expected,
                        actual=actual,
                    )
            modules = sorted(package_root.glob("lib/modules/**/amdgpu.ko*"))
            self.check(
                "amdgpu-module-packaged",
                bool(modules),
                "Kernel image package contains the AMDGPU module",
                modules=[str(p.relative_to(package_root)) for p in modules],
            )

    def audit_bootchain(self, pins: dict[str, str], repo_commit: str,
                        build_log: Path, command_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        self.verify_armbian_firmware_cli_pin(pins, build_log)
        package = self.latest_package("linux-u-boot-orangepi5-plus-current_*.deb")
        self.record_artifact(package, "u-boot-deb")
        build_start_marker = build_log.parent / "build-start.marker"
        artifact_is_fresh = artifact_is_newer_than_marker(package, build_start_marker)
        self.check(
            "u-boot-artifact-built-after-stage-start",
            artifact_is_fresh,
            "U-Boot package was materialized after this stage started; cached pre-build artifacts are rejected",
            artifact_path=str(package),
            artifact_mtime_ns=package.stat().st_mtime_ns if package.is_file() and not package.is_symlink() else None,
            build_start_marker=str(build_start_marker),
            build_start_mtime_ns=build_start_marker.stat().st_mtime_ns if build_start_marker.is_file() and not build_start_marker.is_symlink() else None,
        )
        idbloader_payloads: list[tuple[str, bytes]] = []
        with tempfile.TemporaryDirectory(prefix="mi50-bootchain-audit-") as tmp:
            root = Path(tmp)
            self.unpack_deb(package, root, root)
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
                if filename == "idbloader.img":
                    idbloader_payloads = [
                        (str(p.relative_to(root)), p.read_bytes())
                        for p in matches if p.is_file() and not p.is_symlink()
                    ]
            self.details["u_boot_binary_files"] = binaries

        selected_u_boot_checkout = self.armbian_uboot_checkout_from_command_log(
            command_log, pins["MI50_UBOOT_COMMIT"]
        )
        u_boot_root = self.find_git_source(
            pins["MI50_UBOOT_SOURCE_URL"],
            pins["MI50_UBOOT_COMMIT"],
            allow_armbian_worktree=True,
            expected_checkout=selected_u_boot_checkout,
        )
        rkbin_root = self.armbian_rkbin_checkout_from_command_log(
            command_log, pins["MI50_RKBIN_COMMIT"], pins["MI50_RKBIN_SOURCE_URL"]
        )
        self.sources["u_boot"]["checkout"] = str(u_boot_root)
        self.sources["rkbin"]["checkout"] = str(rkbin_root)
        binary_hashes = {}
        for blob_key in (RK3588_DDR_BLOB_KEY, RK3588_BL31_BLOB_KEY):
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

        build_log_text = build_log.read_text(encoding="utf-8", errors="replace") if build_log.is_file() else ""
        self.check("bootchain-build-log", bool(build_log_text),
                   "Armbian boot-chain build log was retained", log=str(build_log))
        if command_log.is_symlink() or not command_log.is_file():
            raise FileNotFoundError(f"Raw Armbian command log is missing or symlinked: {command_log}")
        raw_command_log_text = command_log.read_text(encoding="utf-8", errors="replace")
        command_evidence = bootchain_command_log_evidence(raw_command_log_text, pins)
        self.details["bootchain_command_log_evidence"] = command_evidence
        self.check("bootchain-log-spl-blobs", command_evidence["spl_blobs_scenario"],
                   "Armbian executed the pinned RK3588 SPL-plus-firmware-blob boot scenario",
                   scenario=pins["MI50_RK3588_BOOT_SCENARIO"], command_log=str(command_log))
        ddr_blob_path = rkbin_root / pins[RK3588_DDR_BLOB_KEY]
        ddr_blob_data = (
            ddr_blob_path.read_bytes()
            if ddr_blob_path.is_file() and not ddr_blob_path.is_symlink()
            else b""
        )
        embedded_ddr_images = [
            {"path": path, "offset": RK3588_IDBLOADER_INIT_DATA_OFFSET}
            for path, image_data in idbloader_payloads
            if rk3588_idbloader_contains_ddr_blob(image_data, ddr_blob_data)
        ]
        self.details["rk3588_ddr_blob_in_idbloader"] = {
            "source_path": str(ddr_blob_path),
            "sha256": self.sha256(ddr_blob_path) if ddr_blob_data else None,
            "size_bytes": len(ddr_blob_data),
            "init_data_offset": RK3588_IDBLOADER_INIT_DATA_OFFSET,
            "embedded_images": embedded_ddr_images,
        }
        self.check("bootchain-log-rk3588-ddr-blob", bool(embedded_ddr_images),
                   "Packaged RK3588 IDB loader embeds the exact pinned DDR blob at the Rockchip init-data offset",
                   expected_blob=pins[RK3588_DDR_BLOB_KEY],
                   source_path=str(ddr_blob_path),
                   source_sha256=self.sha256(ddr_blob_path) if ddr_blob_data else None,
                   source_size_bytes=len(ddr_blob_data),
                   init_data_offset=RK3588_IDBLOADER_INIT_DATA_OFFSET,
                   embedded_images=embedded_ddr_images)
        self.check("bootchain-log-rk3588-bl31-blob", command_evidence["rk3588_bl31_blob"],
                   "U-Boot compile command names the pinned Rockchip BL31 blob",
                   expected_blob=pins[RK3588_BL31_BLOB_KEY], command_log=str(command_log))
        self.check("bootchain-log-uboot", command_evidence["uboot_compile"],
                   "Armbian command log records the U-Boot compilation stage",
                   command_log=str(command_log))
        self.check("bootchain-atf-not-compiled", not command_evidence["atf_compile"],
                   "Separate Trusted Firmware-A compilation was not selected for the spl-blobs profile",
                   command_log=str(command_log))
        self.details["trusted_firmware_a"] = {
            "compiled": False,
            "reason": "Armbian RK3588 spl-blobs uses the pinned rkbin BL31 binary",
            "bl31_blob": pins[RK3588_BL31_BLOB_KEY],
        }

    def audit_firmware(self, pins: dict[str, str], repo_commit: str,
                       build_log: Path, command_log: Path) -> None:
        self.verify_common(pins, repo_commit)
        self.verify_armbian_firmware_cli_pin(pins, build_log)
        if command_log.is_symlink() or not command_log.is_file():
            raise FileNotFoundError(f"Raw Armbian command log is missing or symlinked: {command_log}")
        raw_command_log_text = command_log.read_text(encoding="utf-8", errors="replace")
        self.details["command_log_path"] = str(command_log.resolve())
        self.details["command_log_sha256"] = self.sha256(command_log)

        package = self.latest_package("armbian-firmware-full_*.deb")
        self.record_artifact(package, "full-firmware-deb")
        build_start_marker = build_log.parent / "build-start.marker"
        artifact_is_fresh = artifact_is_newer_than_marker(package, build_start_marker)
        self.check(
            "firmware-artifact-built-after-stage-start",
            artifact_is_fresh,
            "Full firmware package was materialized after this stage started; cached pre-build artifacts are rejected",
            artifact_path=str(package),
            artifact_mtime_ns=package.stat().st_mtime_ns if package.is_file() and not package.is_symlink() else None,
            build_start_marker=str(build_start_marker),
            build_start_mtime_ns=build_start_marker.stat().st_mtime_ns if build_start_marker.is_file() and not build_start_marker.is_symlink() else None,
        )
        control_text = self.dpkg_deb(self.build_root, ["-f", package]).stdout
        control_fields = {
            key.lower(): value.strip()
            for key, value in re.findall(r"(?m)^([A-Za-z0-9-]+):[ \t]*(.*)$", control_text)
        }
        package_original_hash = control_fields.get("armbian-original-hash", "")
        package_identity_ok = (
            control_fields.get("package") == FIRMWARE_PACKAGE
            and control_fields.get("architecture") == "all"
        )
        self.check(
            "firmware-package-control-metadata",
            package_identity_ok,
            "Debian control metadata identifies the full firmware package and architecture",
            package=control_fields.get("package"),
            architecture=control_fields.get("architecture"),
            version=control_fields.get("version"),
            armbian_original_hash=package_original_hash or None,
        )
        self.details["firmware_package"] = {
            "package": control_fields.get("package"),
            "version": control_fields.get("version"),
            "architecture": control_fields.get("architecture"),
            "armbian_original_hash": package_original_hash or None,
        }

        source_specs = (
            (
                "armbian_firmware",
                pins["MI50_ARMBIAN_FIRMWARE_SOURCE_URL"],
                pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
                pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
                "armbian-firmware-git",
                False,
            ),
            (
                "linux_firmware",
                pins["MI50_LINUX_FIRMWARE_SOURCE_URL"],
                pins["MI50_LINUX_FIRMWARE_COMMIT"],
                pins["MI50_LINUX_FIRMWARE_REF"].removeprefix("tag:"),
                "linux-firmware-git",
                True,
            ),
        )
        source_candidates = {
            name: self.build_root / "cache/sources" / source_dir
            for name, _repository, _commit, _ref_name, source_dir, _require_head in source_specs
        }
        source_present = {
            name: path.exists() or path.is_symlink()
            for name, path in source_candidates.items()
        }
        source_paths: dict[str, Path | None] = {}
        if all(source_present.values()):
            for name, repository, commit, ref_name, source_dir, require_head in source_specs:
                try:
                    source_path, source_evidence = self.find_firmware_git_source_from_fetch_log(
                        command_log,
                        source_name=source_dir,
                        repository=repository,
                        ref_name=ref_name,
                        expected_commit=commit,
                        require_head=require_head,
                    )
                except (OSError, ValueError, subprocess.CalledProcessError) as exc:
                    self.check(
                        f"{name.replace('_', '-')}-source-provenance",
                        False,
                        "Pinned firmware source is bound to its canonical Git cache, FETCH_HEAD URL, ref and commit",
                        source_directory=str(source_candidates[name]),
                        repository=repository,
                        ref=ref_name,
                        expected_commit=commit,
                        error=f"{type(exc).__name__}: {exc}",
                    )
                    raise
                source_paths[name] = source_path
                self.details.setdefault("firmware_source_fetches", {})[name] = source_evidence
                self.check(
                    f"{name.replace('_', '-')}-source-provenance",
                    True,
                    "Pinned firmware source is bound to its canonical Git cache, FETCH_HEAD URL, ref and commit",
                    **source_evidence,
                )
                if name == "armbian_firmware":
                    self.sources[name]["git_object_database"] = str(source_path)
                    self.sources[name]["provenance"] = "local-fetched-git-object"
                else:
                    self.sources[name]["checkout"] = str(source_path)
                    self.sources[name]["provenance"] = "local-source-checkout"
                self.sources[name]["commit"] = commit
                self.sources[name]["tree"] = source_evidence["tree"]
            provenance_mode = "local-fetched-git-source"
        elif not any(source_present.values()):
            evidence = firmware_cache_command_log_evidence(
                raw_command_log_text, pins, package_original_hash
            )
            self.details["firmware_cache_provenance"] = evidence
            for check_name, passed in evidence["checks"].items():
                self.check(
                    f"firmware-cache-{check_name.replace('_', '-')}",
                    passed,
                    "Remote OCI cache evidence binds the package to immutable firmware inputs",
                    artifact_reference=evidence["artifact_reference"],
                    artifact_original_hash=evidence["artifact_original_hash"],
                    armbian_firmware_commit=evidence["armbian_firmware_commit"],
                    linux_firmware_commit=evidence["linux_firmware_commit"],
                    framework_bash_hash=evidence["framework_bash_hash"],
                    oci_manifest_digest=evidence["oci_manifest_digest"],
                )
            if not evidence["valid"]:
                raise ValueError(
                    "Remote firmware cache provenance did not satisfy every immutable source and artifact check"
                )
            self.sources["armbian_firmware"]["provenance"] = "verified-remote-oci-cache"
            self.sources["linux_firmware"]["provenance"] = "verified-remote-oci-cache"
            self.sources["armbian_firmware"]["oci_manifest_digest"] = evidence["oci_manifest_digest"]
            self.sources["linux_firmware"]["oci_manifest_digest"] = evidence["oci_manifest_digest"]
            provenance_mode = "verified-remote-oci-cache"
        else:
            missing_sources = [name for name, present in source_present.items() if not present]
            raise FileNotFoundError(
                "Firmware source cache is partial; refusing to mix local Git evidence "
                f"with remote-cache evidence (missing: {missing_sources})"
            )

        firmware_script = self.build_root / "lib/functions/compilation/packages/firmware-deb.sh"
        firmware_script_text = (
            firmware_script.read_text(encoding="utf-8", errors="replace")
            if firmware_script.is_file() and not firmware_script.is_symlink()
            else ""
        )
        firmware_contract = {
            "armbian_fetch_without_checkout": (
                'do_checkout="no"' in firmware_script_text
                and "armbian-firmware-git" in firmware_script_text
                and "fetch_from_repo" in firmware_script_text
            ),
            "armbian_archive_uses_fetched_commit": (
                "armbian_firmware_git_sha1" in firmware_script_text
                and "archive --format=tar" in firmware_script_text
            ),
            "linux_firmware_installs_from_pinned_checkout": (
                "linux-firmware-git" in firmware_script_text
                and "run_host_command_logged make DESTDIR=" in firmware_script_text
                and "FIRMWAREDIR=/lib/firmware install" in firmware_script_text
            ),
        }
        self.details["firmware_package_source_contract"] = {
            "path": str(firmware_script),
            **firmware_contract,
        }
        self.check(
            "firmware-package-source-contract",
            all(firmware_contract.values()),
            "Pinned Armbian firmware packaging logic archives the selected Armbian commit and installs from the selected Linux firmware checkout",
            path=str(firmware_script),
            **firmware_contract,
        )
        if not all(firmware_contract.values()):
            raise ValueError("Pinned Armbian firmware package source contract did not match the expected fetch/archive/install logic")

        with tempfile.TemporaryDirectory(prefix="mi50-firmware-audit-") as tmp:
            root = Path(tmp)
            self.unpack_deb(package, root, root)
            firmware_root = root / "lib/firmware/amdgpu"
            if not firmware_root.exists():
                firmware_root = root / "usr/lib/firmware/amdgpu"
            blobs = sorted(
                path for path in firmware_root.glob("vega20_*")
                if path.is_file() or path.is_symlink()
            ) if firmware_root.is_dir() else []
            required_blobs = {
                "vega20_asd.bin", "vega20_ce.bin", "vega20_ip_discovery.bin",
                "vega20_me.bin", "vega20_mec.bin", "vega20_mec2.bin",
                "vega20_pfp.bin", "vega20_rlc.bin", "vega20_sdma.bin",
                "vega20_sdma1.bin", "vega20_smc.bin", "vega20_sos.bin",
                "vega20_ta.bin", "vega20_uvd.bin", "vega20_vce.bin",
            }
            actual_blob_names = {path.name for path in blobs}
            self.check(
                "vega20-firmware-present",
                bool(blobs),
                "Full firmware package contains Vega20 firmware required by AMDGPU",
                firmware_directory=str(firmware_root),
                files=sorted(actual_blob_names),
            )
            self.check(
                "vega20-firmware-required-set",
                required_blobs.issubset(actual_blob_names),
                "Full firmware package contains the pinned Vega20 firmware payload set",
                missing=sorted(required_blobs - actual_blob_names),
            )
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
        self.check(
            "firmware-build-log",
            bool(log_text),
            "Armbian firmware build log was retained",
            log=str(build_log),
        )
        combined_log_text = raw_command_log_text + "\n" + log_text
        source_pin_evidence = firmware_source_pin_evidence(
            pins,
            provenance_mode,
            self.details.get("firmware_source_fetches", {}),
            self.details.get("firmware_cache_provenance", {}),
        )
        self.details["firmware_pin_evidence"] = source_pin_evidence
        self.check(
            "firmware-pin-in-build-evidence",
            source_pin_evidence["valid"],
            "Retained Git fetch metadata or immutable OCI manifest binds both firmware refs and resolved commits",
            armbian_firmware_ref=pins["MI50_ARMBIAN_FIRMWARE_REF"],
            armbian_firmware_commit=pins["MI50_ARMBIAN_FIRMWARE_COMMIT"],
            linux_firmware_ref=pins["MI50_LINUX_FIRMWARE_REF"],
            linux_firmware_commit=pins["MI50_LINUX_FIRMWARE_COMMIT"],
            provenance_mode=provenance_mode,
            evidence_checks=source_pin_evidence["checks"],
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
    parser.add_argument(
        "--command-log",
        type=Path,
        help="Raw component command log (defaults to command.log beside --build-log)",
    )
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--repo-commit", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--build-threads", type=int, required=True)
    parser.add_argument("--builder-commit", required=True)
    args = parser.parse_args()
    if args.build_threads < 1:
        parser.error("--build-threads must be a positive integer")
    if not re.fullmatch(r"[0-9a-f]{40}", args.builder_commit):
        parser.error("--builder-commit must be a full 40-character commit SHA")

    audit = Audit(args.stage, args.repo_root.resolve(), args.build_root.resolve(), args.run_id)
    audit.repo_commit = args.repo_commit
    audit.details["build_threads"] = args.build_threads
    audit.details["builder_commit"] = args.builder_commit
    try:
        audit.details["auditor_commit"] = audit.git_commit(audit.repo_root)
    except Exception as exc:
        audit.check(
            "auditor-source-commit",
            False,
            "Auditor source checkout has a readable exact Git commit",
            error=f"{type(exc).__name__}: {exc}",
        )
    try:
        pins = audit.load_pins()
        if args.stage == "kernel":
            command_log = args.command_log or (args.build_log.parent / "command.log")
            audit.audit_kernel(pins, args.repo_commit, args.build_log, command_log)
        elif args.stage == "bootchain":
            command_log = args.command_log or (args.build_log.parent / "command.log")
            audit.audit_bootchain(pins, args.repo_commit, args.build_log, command_log)
        else:
            command_log = args.command_log or (args.build_log.parent / "command.log")
            audit.audit_firmware(pins, args.repo_commit, args.build_log, command_log)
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
