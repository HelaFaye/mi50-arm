#!/usr/bin/env python3
"""Static contract tests for the staged MI50 headless image pipeline."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PINS_PATH = ROOT / "armbian/config/mi50-bringup-source-pins.env"
PINS = dict(
    line.split("=", 1)
    for line in PINS_PATH.read_text(encoding="utf-8").splitlines()
    if line and not line.startswith("#")
)
FAMILY = (ROOT / "armbian/config/sources/families/rockchip-rk3588.conf").read_text()
PREPARE = (ROOT / "scripts/prepare-mi50-bringup-image.sh").read_text()
EXTENSION = (ROOT / "armbian/extensions/mi50-amdgpu.sh").read_text()
LEGACY_FAMILY_SHA256 = "87bf3350cf39e028c05e86ff05dab463eaa52641e29121e0e2ce5f0dab74dd92"
LEGACY_FAMILY_FIXTURE = ROOT / "tests/fixtures/mi50-headless/rk3588-family-before-late-uboot-hook-at-6f41cf8.conf"
LEGACY_FAMILY_RESTORE_SHA256 = "10dd912d007ddce7e21e471829f378276093df4c5cca23a86a4d1ff13dfda40d"
LEGACY_FAMILY_RESTORE_FIXTURE = ROOT / "tests/fixtures/mi50-headless/rk3588-family-before-core-hook-snapshot.conf"
LEGACY_FAMILY_KERNEL_BUILDER_SHA256 = "8ace0a06c74627596fc8cfffc5826770ea2412e3eee7f7da75297f7989a1f4c7"
LEGACY_FAMILY_KERNEL_BUILDER_COMMIT = "8081d83bccc947a0bece035b031ba8da0fc3ae9c"
LEGACY_FAMILY_KERNEL_BUILDER_FIXTURE = ROOT / "tests/fixtures/mi50-headless/rk3588-family-at-builder-8081d83.conf"
LEGACY_AMDGPU_EXTENSION_SHA256 = "1a2fb34d96b1053d380287806c8ea2b07d0f3e296d1af080457ae32d9a6407d0"
LEGACY_AMDGPU_EXTENSION_COMMIT = "aa51dc60893fef128100cb10b551eaf6f885b78c"
LEGACY_AMDGPU_EXTENSION_FIXTURE = ROOT / "tests/fixtures/mi50-headless/mi50-amdgpu-before-ttm-rebuild-hook-at-aa51dc6.sh"
LEGACY_AMDGPU_EXTENSION_TTM_ONLY_SHA256 = "d96b04dc450698d6821e74868cb069bd326ae2b6be678644781db61a8713ffe5"
LEGACY_AMDGPU_EXTENSION_TTM_ONLY_COMMIT = "4b53d010d7cd42de27a578560355da3037dbd9c9"
LEGACY_AMDGPU_EXTENSION_TTM_ONLY_FIXTURE = ROOT / "tests/fixtures/mi50-headless/mi50-amdgpu-ttm-only-at-4b53d01.sh"
AUDIT = (ROOT / "scripts/audit-mi50-bringup-component.py").read_text()
COMPONENT = (ROOT / "scripts/ci-build-mi50-bringup-component.sh").read_text()
BOOTCHAIN_COMMAND = COMPONENT.split("  bootchain)\n", 1)[1].split("  firmware)\n", 1)[0]
FIRMWARE_COMMAND = COMPONENT.split("  firmware)\n", 1)[1].split("esac", 1)[0]
GATES = (ROOT / "scripts/verify-mi50-bringup-stage-gates.py").read_text()
IMAGE = (ROOT / "scripts/ci-build-mi50-bringup-image.sh").read_text()
VERIFY = (ROOT / "scripts/verify-mi50-bringup-image.sh").read_text()
LOCAL = (ROOT / "scripts/run-mi50-headless-bringup-local.sh").read_text()
LOCAL_COMPACT = " ".join(LOCAL.split())
ATTEST = (ROOT / "scripts/attest-mi50-bringup-component.py").read_text()
CI_EVIDENCE = (ROOT / "scripts/verify-mi50-headless-ci-evidence.py").read_text()
CI_WORKFLOW = (ROOT / ".github/workflows/ci.yml").read_text()
DOCS = (ROOT / "docs/MI50-IMAGE-CI.md").read_text()
PCI_HELPER = (ROOT / "scripts/mi50-bringup-pci.py").read_text()
COLLECTOR = (ROOT / "scripts/mi50-bringup-collect.py").read_text()
CUSTOMIZER = (ROOT / "armbian/image/overlay/mi50-bringup-customize-image-resolute.sh").read_text()
HARDWARE_DOCS = (ROOT / "docs/HARDWARE.md").read_text()

def nested_worktree_is_found() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load component audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-source-discovery-test-") as temp:
        build_root = Path(temp)
        checkout = build_root / "cache/sources/linux-kernel-worktree/6.18__rockchip64__arm64"
        checkout.mkdir(parents=True)
        subprocess.run(["git", "init", str(checkout)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.email", "mi50-test@example.invalid"], check=True)
        (checkout / "README").write_text("nested Armbian-style worktree\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(checkout), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(checkout), "commit", "-m", "fixture"], check=True, capture_output=True)
        commit = subprocess.run(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        repository = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
        subprocess.run(["git", "-C", str(checkout), "remote", "add", "origin", repository], check=True)
        audit = module.Audit("kernel", ROOT, build_root, "test-run")
        return audit.find_git_source(repository, commit) == checkout


NESTED_WORKTREE_FOUND = nested_worktree_is_found()


def armbian_linked_worktree_is_found_without_origin() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-armbian-linked-worktree-test-") as temp:
        build_root = Path(temp)
        source_repo = build_root / "fixture-source"
        source_repo.mkdir()
        subprocess.run(["git", "init", "-q", str(source_repo)], check=True)
        subprocess.run(["git", "-C", str(source_repo), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(source_repo), "config", "user.email", "mi50-test@example.invalid"], check=True)
        (source_repo / "README").write_text("pinned kernel fixture\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(source_repo), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(source_repo), "commit", "-m", "pinned kernel"], check=True, capture_output=True)
        commit = subprocess.run(
            ["git", "-C", str(source_repo), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

        bare_repo = build_root / "cache/git-bare/kernel/.git"
        bare_repo.parent.mkdir(parents=True)
        subprocess.run(["git", "clone", "--bare", str(source_repo), str(bare_repo)], check=True, capture_output=True)
        subprocess.run(["git", "--git-dir", str(bare_repo), "remote", "remove", "origin"], check=True)

        checkout = build_root / "cache/sources/linux-kernel-worktree/6.18__rockchip64__arm64"
        checkout.parent.mkdir(parents=True)
        subprocess.run(
            ["git", "--git-dir", str(bare_repo), "worktree", "add", "--detach", str(checkout), commit],
            check=True, capture_output=True,
        )
        if not (checkout / ".git").is_file():
            return False

        repository = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
        audit = module.Audit("kernel", ROOT, build_root, "test-run")
        try:
            audit.find_git_source(repository, commit)
        except FileNotFoundError:
            pass
        else:
            return False

        found = audit.find_git_source(repository, commit, allow_armbian_worktree=True)
        common_dir = Path(audit.git_at(
            found, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ).stdout.strip()).resolve()
        expected_cache = (build_root / "cache/git-bare").resolve()
        return (
            found == checkout
            and common_dir != expected_cache
            and expected_cache in common_dir.parents
            and audit.git_commit(found) == commit
        )


ARMBIAN_LINKED_WORKTREE_FOUND = armbian_linked_worktree_is_found_without_origin()


def component_artifact_freshness_regression() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit_freshness", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load component audit freshness helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-component-artifact-freshness-test-") as temp:
        root = Path(temp)
        marker = root / "build-start.marker"
        artifact = root / "component-package.deb"
        marker.write_text("stage start\\n", encoding="utf-8")
        artifact.write_bytes(b"cached component package")
        os.utime(marker, ns=(2_000_000_000, 2_000_000_000))
        os.utime(artifact, ns=(1_999_999_999, 1_999_999_999))
        stale_rejected = not module.artifact_is_newer_than_marker(artifact, marker)
        os.utime(artifact, ns=(2_000_000_001, 2_000_000_001))
        current_accepted = module.artifact_is_newer_than_marker(artifact, marker)
        artifact_link = root / "component-package-link.deb"
        artifact_link.symlink_to(artifact)
        symlink_rejected = not module.artifact_is_newer_than_marker(artifact_link, marker)
        return stale_rejected and current_accepted and symlink_rejected


COMPONENT_ARTIFACT_FRESHNESS_REGRESSION = component_artifact_freshness_regression()


def armbian_rkbin_checkout_is_bound_from_command_log() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-armbian-rkbin-cache-test-") as temp:
        build_root = Path(temp)
        checkout = build_root / "cache/sources/rkbin-tools"
        checkout.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(checkout)], check=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.email", "mi50-test@example.invalid"], check=True)
        (checkout / "README").write_text("pinned Armbian rkbin fixture\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(checkout), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(checkout), "commit", "-m", "pinned rkbin fixture"], check=True, capture_output=True)
        commit = subprocess.run(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        (checkout / ".commit_id").write_text(commit + "\n", encoding="utf-8")
        command_log = build_root / "bootchain/command.log"
        command_log.parent.mkdir()
        command_log.write_text(
            f"Getting sources from Git [ rkbin-tools {commit} ]\n"
            f"Git commit/sha1 already checked out [ rkbin-tools commit:{commit} ]\n"
            "Installing [ rkbin-tools ]\n",
            encoding="utf-8",
        )

        audit = module.Audit("bootchain", ROOT, build_root, "test-run")
        try:
            found = audit.armbian_rkbin_checkout_from_command_log(
                command_log, commit, PINS["MI50_RKBIN_SOURCE_URL"]
            )
        except (FileNotFoundError, ValueError, subprocess.CalledProcessError):
            return False

        colored_log = build_root / "bootchain/command-colored.log"
        colored_log.write_text(
            f"\x1b[0m\x1b[1;30m[🐳|\x1b[0m🌱\x1b[0m] \x1b[0mGetting sources from Git [\x1b[1;32m rkbin-tools {commit} \x1b[0m]\x1b[0m\n"
            f"\x1b[0m\x1b[1;30m[🐳|\x1b[0m💖\x1b[0m] \x1b[0mGit commit/sha1 already checked out [\x1b[0;32m rkbin-tools commit:{commit} \x1b[0m]\x1b[0m\n"
            "\x1b[0m\x1b[1;30m[🐳|\x1b[0m🌱\x1b[0m] \x1b[0mInstalling [\x1b[1;32m rkbin-tools \x1b[0m]\x1b[0m\n",
            encoding="utf-8",
        )
        colored_log_bytes = colored_log.read_bytes()
        colored_audit = module.Audit("bootchain", ROOT, build_root, "colored-test-run")
        try:
            colored_found = colored_audit.armbian_rkbin_checkout_from_command_log(
                colored_log, commit, PINS["MI50_RKBIN_SOURCE_URL"]
            )
            colored_log_accepted = colored_found == checkout
        except (FileNotFoundError, ValueError, subprocess.CalledProcessError):
            colored_log_accepted = False
        colored_log_preserved = colored_log.read_bytes() == colored_log_bytes

        common_dir = Path(audit.git_at(
            found, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ).stdout.strip()).resolve()
        remote = subprocess.run(
            ["git", "-C", str(found), "remote", "-v"],
            check=True, capture_output=True, text=True,
        ).stdout
        bad_log = build_root / "bootchain/command-wrong-commit.log"
        bad_log.write_text(
            f"Getting sources from Git [ rkbin-tools {'a' * 40} ]\n"
            f"Git commit/sha1 already checked out [ rkbin-tools commit:{'a' * 40} ]\n"
            "Installing [ rkbin-tools ]\n",
            encoding="utf-8",
        )
        try:
            audit.armbian_rkbin_checkout_from_command_log(
                bad_log, commit, PINS["MI50_RKBIN_SOURCE_URL"]
            )
        except ValueError:
            wrong_log_rejected = True
        else:
            wrong_log_rejected = False

        duplicate_log = build_root / "bootchain/command-duplicate.log"
        duplicate_log.write_text(
            f"Getting sources from Git [ rkbin-tools {commit} ]\n"
            f"Getting sources from Git [ rkbin-tools {commit} ]\n"
            f"Git commit/sha1 already checked out [ rkbin-tools commit:{commit} ]\n"
            "Installing [ rkbin-tools ]\n",
            encoding="utf-8",
        )
        try:
            audit.armbian_rkbin_checkout_from_command_log(
                duplicate_log, commit, PINS["MI50_RKBIN_SOURCE_URL"]
            )
        except ValueError:
            duplicate_log_rejected = True
        else:
            duplicate_log_rejected = False

        missing_install_log = build_root / "bootchain/command-missing-install.log"
        missing_install_log.write_text(
            f"Getting sources from Git [ rkbin-tools {commit} ]\n"
            f"Git commit/sha1 already checked out [ rkbin-tools commit:{commit} ]\n",
            encoding="utf-8",
        )
        try:
            audit.armbian_rkbin_checkout_from_command_log(
                missing_install_log, commit, PINS["MI50_RKBIN_SOURCE_URL"]
            )
        except ValueError:
            missing_install_rejected = True
        else:
            missing_install_rejected = False

        return (
            found == checkout
            and common_dir == (checkout / ".git").resolve()
            and not remote.strip()
            and (checkout / ".commit_id").read_text().strip() == commit
            and audit.details.get("rkbin_source_selection", {}).get("head") == commit
            and wrong_log_rejected
            and colored_log_accepted
            and colored_log_preserved
            and duplicate_log_rejected
            and missing_install_rejected
        )


ARMBIAN_RKBIN_SOURCE_FOUND = armbian_rkbin_checkout_is_bound_from_command_log()


def bootchain_command_log_markers_are_bound() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    fixture = (
        "\x1b[0m[🌱\x1b[0m] \x1b[0mboots with spl-blobs scenario\x1b[0m\n"
        "\x1b[0m[🌱\x1b[0m] \x1b[0mCompiling u-boot [\x1b[1;32m "
        "/armbian/cache/sources/u-boot-worktree/u-boot-orangepi5-plus/"
        "39cd993e5d6296635438e84f4576b3a9bf76f86e "
        "BL31=/armbian/cache/sources/rkbin-tools/"
        "rk35/rk3588_bl31_v1.48.elf \x1b[0m]\x1b[0m\n"
    )
    evidence = module.bootchain_command_log_evidence(fixture, PINS)
    return (
        evidence["spl_blobs_scenario"]
        and evidence["rk3588_bl31_blob"]
        and evidence["uboot_compile"]
        and not evidence["atf_compile"]
    )


BOOTCHAIN_COMMAND_LOG_MARKERS_FOUND = bootchain_command_log_markers_are_bound()


def rk3588_ddr_idbloader_payload_is_bound() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    ddr_blob = b"rk3588-ddr-fixture\x00" + bytes(range(256)) * 9
    offset = module.RK3588_IDBLOADER_INIT_DATA_OFFSET
    image = bytearray(offset + len(ddr_blob) + 4096)
    image[offset:offset + len(ddr_blob)] = ddr_blob
    wrong_offset_image = bytearray(offset + 512 + len(ddr_blob) + 4096)
    wrong_offset_image[offset + 512:offset + 512 + len(ddr_blob)] = ddr_blob
    corrupted_image = bytearray(image)
    corrupted_image[offset + 17] ^= 0xFF

    return (
        offset == 2048
        and module.rk3588_idbloader_contains_ddr_blob(bytes(image), ddr_blob)
        and not module.rk3588_idbloader_contains_ddr_blob(bytes(wrong_offset_image), ddr_blob)
        and not module.rk3588_idbloader_contains_ddr_blob(bytes(corrupted_image), ddr_blob)
        and not module.rk3588_idbloader_contains_ddr_blob(bytes(image), b"")
    )


RK3588_DDR_IDBLOADER_PAYLOAD_FOUND = rk3588_ddr_idbloader_payload_is_bound()


def bootchain_selected_worktree_is_bound_from_command_log() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-uboot-duplicate-worktrees-test-") as temp:
        root = Path(temp)
        source_repo = root / "fixture-source"
        source_repo.mkdir()
        subprocess.run(["git", "init", "-q", str(source_repo)], check=True)
        subprocess.run(["git", "-C", str(source_repo), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(source_repo), "config", "user.email", "mi50-test@example.invalid"], check=True)
        (source_repo / "README").write_text("pinned Radxa U-Boot fixture\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(source_repo), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(source_repo), "commit", "-m", "pinned U-Boot fixture"], check=True, capture_output=True)
        commit = subprocess.run(
            ["git", "-C", str(source_repo), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

        build_root = root / "armbian-build"
        bare_repo = build_root / "cache/git-bare/u-boot/.git"
        bare_repo.parent.mkdir(parents=True)
        subprocess.run(["git", "clone", "--bare", str(source_repo), str(bare_repo)], check=True, capture_output=True)
        subprocess.run(["git", "--git-dir", str(bare_repo), "remote", "remove", "origin"], check=True)

        worktree_root = build_root / "cache/sources/u-boot-worktree/u-boot-orangepi5-plus"
        worktree_root.mkdir(parents=True)
        selected = worktree_root / commit
        alias = worktree_root / "v2026.01"
        for checkout in (selected, alias):
            subprocess.run(
                ["git", "--git-dir", str(bare_repo), "worktree", "add", "--detach", str(checkout), commit],
                check=True, capture_output=True,
            )

        relative = f"u-boot-worktree/u-boot-orangepi5-plus/{commit}"
        command_log = root / "bootchain/command.log"
        command_log.parent.mkdir()
        command_log.write_text(
            f"BOOTSOURCEDIR='{relative}'\n"
            f"Compiling u-boot [2017.09 /armbian/cache/sources/{relative}]\n",
            encoding="utf-8",
        )
        audit = module.Audit("bootchain", ROOT, build_root, "test-run")
        try:
            selected_from_log = audit.armbian_uboot_checkout_from_command_log(command_log, commit)
            found = audit.find_git_source(
                "https://github.com/radxa/u-boot.git",
                commit,
                allow_armbian_worktree=True,
                expected_checkout=selected_from_log,
            )
        except (FileNotFoundError, ValueError, subprocess.CalledProcessError):
            return False

        try:
            audit.find_git_source(
                "https://github.com/radxa/u-boot.git",
                commit,
                allow_armbian_worktree=True,
            )
        except FileNotFoundError:
            duplicate_detection_still_fails_closed = True
        else:
            duplicate_detection_still_fails_closed = False

        common_dir = Path(audit.git_at(
            found, ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ).stdout.strip()).resolve()
        expected_cache = (build_root / "cache/git-bare").resolve()
        return (
            selected_from_log == selected
            and found == selected
            and alias != selected
            and audit.git_commit(alias) == commit
            and duplicate_detection_still_fails_closed
            and expected_cache in common_dir.parents
            and audit.details.get("command_log_sha256") == hashlib.sha256(command_log.read_bytes()).hexdigest()
        )


BOOTCHAIN_SELECTED_WORKTREE_FROM_COMMAND_LOG = bootchain_selected_worktree_is_bound_from_command_log()


def fetched_firmware_commit_is_found_without_checkout() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-firmware-object-test-") as temp:
        build_root = Path(temp)
        source_root = build_root / "cache/sources"
        source_root.mkdir(parents=True)
        armbian = source_root / "armbian-firmware-git"
        linux = source_root / "linux-firmware-git"
        repository_armbian = "https://github.com/armbian/firmware.git"
        repository_linux = "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git"

        def initialize_source(path: Path, content: str) -> str:
            path.mkdir()
            subprocess.run(["git", "init", str(path)], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(path), "config", "user.name", "MI50 test"], check=True)
            subprocess.run(["git", "-C", str(path), "config", "user.email", "mi50-test@example.invalid"], check=True)
            (path / "README").write_text(content, encoding="utf-8")
            subprocess.run(["git", "-C", str(path), "add", "README"], check=True)
            subprocess.run(["git", "-C", str(path), "commit", "-m", "selected"], check=True, capture_output=True)
            return subprocess.run(
                ["git", "-C", str(path), "rev-parse", "HEAD"],
                check=True, capture_output=True, text=True,
            ).stdout.strip()

        selected_armbian = initialize_source(armbian, "selected armbian archive commit\n")
        (armbian / "README").write_text("later working tree head\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(armbian), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(armbian), "commit", "-m", "later head"], check=True, capture_output=True)
        (armbian / ".git" / "FETCH_HEAD").write_text(
            f"{selected_armbian}\t\tbranch '{selected_armbian}' of https://github.com/armbian/firmware\n",
            encoding="utf-8",
        )

        selected_linux = initialize_source(linux, "selected linux firmware tag commit\n")
        (linux / ".git" / "FETCH_HEAD").write_text(
            f"{selected_linux}\t\ttag '20261224' of https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware\n",
            encoding="utf-8",
        )

        command_log = build_root / "command.log"
        command_log.write_text(
            f"Getting sources from Git [ armbian-firmware-git {selected_armbian} ]\n"
            "From https://github.com/armbian/firmware\n"
            f" * branch {selected_armbian} -> FETCH_HEAD\n"
            f"Skipping checkout [ armbian-firmware-git {selected_armbian} ]\n"
            f"Getting sources from Git [ linux-firmware-git 20261224 ]\n"
            "From https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware\n"
            " * tag 20261224 -> FETCH_HEAD\n",
            encoding="utf-8",
        )
        audit = module.Audit("firmware", ROOT, build_root, "test-run")
        found_armbian, arm_evidence = audit.find_firmware_git_source_from_fetch_log(
            command_log,
            source_name="armbian-firmware-git",
            repository=repository_armbian,
            ref_name=selected_armbian,
            expected_commit=selected_armbian,
            require_head=False,
        )
        found_linux, linux_evidence = audit.find_firmware_git_source_from_fetch_log(
            command_log,
            source_name="linux-firmware-git",
            repository=repository_linux,
            ref_name="20261224",
            expected_commit=selected_linux,
            require_head=True,
        )
        # A verbose revision line, when explicitly enabled, must not
        # contradict the immutable commit recorded in FETCH_HEAD.
        original_command_log = command_log.read_text(encoding="utf-8")
        command_log.write_text(
            original_command_log.replace(
                f" * branch {selected_armbian} -> FETCH_HEAD\n",
                f" * branch {selected_armbian} -> FETCH_HEAD\n"
                + f"Fetched revision: fetched_revision: {'0' * 40}\n",
            ),
            encoding="utf-8",
        )
        try:
            audit.find_firmware_git_source_from_fetch_log(
                command_log,
                source_name="armbian-firmware-git",
                repository=repository_armbian,
                ref_name=selected_armbian,
                expected_commit=selected_armbian,
                require_head=False,
            )
        except ValueError:
            contradictory_verbose_line_rejected = True
        else:
            contradictory_verbose_line_rejected = False
        command_log.write_text(original_command_log, encoding="utf-8")

        wrong_url = armbian / ".git" / "FETCH_HEAD"
        correct_fetch_head = wrong_url.read_text(encoding="utf-8")
        wrong_url.write_text(
            correct_fetch_head.replace("https://github.com/armbian/firmware", "https://example.invalid/firmware"),
            encoding="utf-8",
        )
        try:
            audit.find_firmware_git_source_from_fetch_log(
                command_log,
                source_name="armbian-firmware-git",
                repository=repository_armbian,
                ref_name=selected_armbian,
                expected_commit=selected_armbian,
                require_head=False,
            )
        except ValueError:
            wrong_url_rejected = True
        else:
            wrong_url_rejected = False

        return (
            found_armbian == armbian
            and found_linux == linux
            and arm_evidence["head"] != selected_armbian
            and linux_evidence["head"] == selected_linux
            and not arm_evidence["configured_remotes"]
            and not linux_evidence["configured_remotes"]
            and contradictory_verbose_line_rejected
            and wrong_url_rejected
        )

ARMBIAN_FIRMWARE_OBJECT_FOUND = fetched_firmware_commit_is_found_without_checkout()


def firmware_source_pin_evidence_uses_verified_git_metadata() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    armbian_url = "https://github.com/armbian/firmware.git"
    linux_url = "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git"
    armbian_commit = "a" * 40
    linux_commit = "b" * 40
    pins = {
        "MI50_ARMBIAN_FIRMWARE_SOURCE_URL": armbian_url,
        "MI50_ARMBIAN_FIRMWARE_REF": f"commit:{armbian_commit}",
        "MI50_ARMBIAN_FIRMWARE_COMMIT": armbian_commit,
        "MI50_LINUX_FIRMWARE_SOURCE_URL": linux_url,
        "MI50_LINUX_FIRMWARE_REF": "tag:20261224",
        "MI50_LINUX_FIRMWARE_COMMIT": linux_commit,
    }

    def source_evidence(repository: str, ref: str, commit: str) -> dict:
        canonical = repository.removesuffix(".git")
        return {
            "repository": repository,
            "ref": ref,
            "commit": commit,
            "fetch_head_match": {"commit": commit, "url": canonical},
            "logged_fetch_urls": [canonical],
        }

    fetches = {
        "armbian_firmware": source_evidence(armbian_url, armbian_commit, armbian_commit),
        "linux_firmware": source_evidence(linux_url, "20261224", linux_commit),
    }
    local = module.firmware_source_pin_evidence(
        pins, "local-fetched-git-source", fetches, {}
    )

    wrong_ref = json.loads(json.dumps(fetches))
    wrong_ref["linux_firmware"]["ref"] = "20261223"
    rejected_ref = module.firmware_source_pin_evidence(
        pins, "local-fetched-git-source", wrong_ref, {}
    )

    wrong_commit = json.loads(json.dumps(fetches))
    wrong_commit["armbian_firmware"]["fetch_head_match"]["commit"] = "c" * 40
    rejected_commit = module.firmware_source_pin_evidence(
        pins, "local-fetched-git-source", wrong_commit, {}
    )

    missing_url = json.loads(json.dumps(fetches))
    missing_url["linux_firmware"]["logged_fetch_urls"] = []
    rejected_url = module.firmware_source_pin_evidence(
        pins, "local-fetched-git-source", missing_url, {}
    )

    cache_passes = module.firmware_source_pin_evidence(
        pins,
        "verified-remote-oci-cache",
        {},
        {"valid": True, "checks": {"manifest_source_revisions": True, "immutable_source_selection": True}},
    )
    cache_fails = module.firmware_source_pin_evidence(
        pins,
        "verified-remote-oci-cache",
        {},
        {"valid": True, "checks": {"manifest_source_revisions": True, "immutable_source_selection": False}},
    )
    unknown_mode = module.firmware_source_pin_evidence(pins, "unknown", {}, {})

    return (
        local["valid"]
        and not rejected_ref["valid"]
        and not rejected_commit["valid"]
        and not rejected_url["valid"]
        and cache_passes["valid"]
        and not cache_fails["valid"]
        and not unknown_mode["valid"]
    )


FIRMWARE_PIN_EVIDENCE_REGRESSION = firmware_source_pin_evidence_uses_verified_git_metadata()


def docker_tmp_patch_applies_and_reverses() -> bool:
    # The fixture is an exact excerpt from armbian/build at the immutable
    # MI50_ARMBIAN_FRAMEWORK_COMMIT. Exercise Git's normal context-aware mode.
    fixture = ROOT / "tests/fixtures/mi50-headless/armbian-mountpoints-at-3342199060c4d79079e2bca39b31ef089697429a.sh"
    patch = ROOT / "armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"
    with tempfile.TemporaryDirectory(prefix="mi50-docker-tmp-patch-test-") as temp:
        checkout = Path(temp)
        target = checkout / "lib/functions/host/mountpoints.sh"
        target.parent.mkdir(parents=True)
        original = fixture.read_bytes()
        target.write_bytes(original)
        subprocess.run(["git", "init", "-q", str(checkout)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.email", "mi50-test@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(checkout), "add", "lib/functions/host/mountpoints.sh"], check=True)
        subprocess.run(["git", "-C", str(checkout), "commit", "-m", "Armbian fixture"], check=True, capture_output=True)
        try:
            subprocess.run(["git", "-C", str(checkout), "apply", "--check", str(patch)], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(checkout), "apply", str(patch)], check=True, capture_output=True)
            patched = target.read_text(encoding="utf-8")
            if '[".tmp"]="docker_kind_linux=bind docker_kind_darwin=anonymous"' not in patched:
                return False
            subprocess.run(["git", "-C", str(checkout), "apply", "--reverse", "--check", str(patch)], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(checkout), "apply", "--reverse", str(patch)], check=True, capture_output=True)
            return target.read_bytes() == original
        except subprocess.CalledProcessError:
            return False


DOCKER_TMP_PATCH_ROUNDTRIP = docker_tmp_patch_applies_and_reverses()


def recovered_attestation_is_fail_closed() -> bool:
    with tempfile.TemporaryDirectory(prefix="mi50-recovered-attestation-test-") as temp:
        stage_dir = Path(temp) / "kernel"
        stage_dir.mkdir()
        build_log = stage_dir / "armbian-build.log"
        build_log.write_text("retained component build log\n", encoding="utf-8")
        artifact = Path(temp) / "component-package.deb"
        artifact.write_bytes(b"synthetic kernel package archive")
        digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        repo_commit, builder_commit, armbian_commit, auditor_commit = (
            "a" * 40, "b" * 40, "c" * 40, "d" * 40
        )
        report = {
            "schema": "mi50-bringup-component-audit-v2",
            "stage": "kernel",
            "run_id": "local-attestation-test",
            "component_status": "PASS",
            "repo_commit": repo_commit,
            "armbian_commit": armbian_commit,
            "details": {
                "build_threads": 4,
                "builder_commit": builder_commit,
                "auditor_commit": auditor_commit,
            },
            "checks": [{"id": "synthetic-pass", "status": "PASS"}],
            "artifacts": [{
                "kind": "kernel-deb-tar",
                "path": str(artifact),
                "size_bytes": artifact.stat().st_size,
                "sha256": digest(artifact),
            }],
        }
        report_path = stage_dir / "audit-recovered.json"
        report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        command = [
            sys.executable, str(ROOT / "scripts/attest-mi50-bringup-component.py"),
            "--stage-dir", str(stage_dir), "--audit-report", report_path.name,
            "--build-log", build_log.name, "--repo-commit", repo_commit,
            "--builder-commit", builder_commit, "--armbian-commit", armbian_commit,
            "--run-id", "local-attestation-test", "--run-attempt", "1",
            "--runner-name", "local-test", "--build-threads", "4",
        ]
        created = subprocess.run(command, check=False, capture_output=True, text=True)
        if created.returncode != 0:
            return False
        attestation_path = stage_dir / "attestation.json"
        attestation = json.loads(attestation_path.read_text(encoding="utf-8"))
        if (
            attestation.get("status") != "PASS"
            or attestation.get("mi50_arm_commit") != repo_commit
            or attestation.get("builder_commit") != builder_commit
            or attestation.get("auditor_commit") != auditor_commit
            or attestation.get("build_threads") != 4
            or attestation.get("audit_report_sha256") != digest(report_path)
            or len(attestation.get("artifacts", [])) != 1
        ):
            return False
        before = attestation_path.read_bytes()
        second = subprocess.run(command, check=False, capture_output=True, text=True)
        return second.returncode != 0 and attestation_path.read_bytes() == before


RECOVERED_ATTESTATION_IS_FAIL_CLOSED = recovered_attestation_is_fail_closed()


def bootchain_attestation_accepts_command_log_sha256() -> bool:
    with tempfile.TemporaryDirectory(prefix="mi50-bootchain-attestation-test-") as temp:
        stage_dir = Path(temp) / "bootchain"
        stage_dir.mkdir()
        build_log = stage_dir / "armbian-build.log"
        build_log.write_text("retained bootchain build log\n", encoding="utf-8")
        command_log = stage_dir / "command.log"
        command_log.write_bytes(b"pinned bootchain command evidence\n")
        artifact = stage_dir / "u-boot-package.deb"
        artifact.write_bytes(b"synthetic U-Boot package")
        digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        repo_commit, builder_commit, armbian_commit, auditor_commit = (
            "a" * 40, "b" * 40, "c" * 40, "d" * 40
        )
        report = {
            "schema": "mi50-bringup-component-audit-v2",
            "stage": "bootchain",
            "run_id": "local-bootchain-attestation-test",
            "component_status": "PASS",
            "repo_commit": repo_commit,
            "armbian_commit": armbian_commit,
            "details": {
                "build_threads": 6,
                "builder_commit": builder_commit,
                "auditor_commit": auditor_commit,
                "command_log_path": str(command_log.resolve()),
                "command_log_sha256": digest(command_log),
            },
            "checks": [{"id": "synthetic-bootchain-pass", "status": "PASS"}],
            "artifacts": [{
                "kind": "u-boot-package",
                "path": str(artifact),
                "size_bytes": artifact.stat().st_size,
                "sha256": digest(artifact),
            }],
        }
        report_path = stage_dir / "audit-bootchain.json"
        report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        command = [
            sys.executable, str(ROOT / "scripts/attest-mi50-bringup-component.py"),
            "--stage-dir", str(stage_dir), "--audit-report", report_path.name,
            "--build-log", build_log.name, "--repo-commit", repo_commit,
            "--builder-commit", builder_commit, "--armbian-commit", armbian_commit,
            "--run-id", "local-bootchain-attestation-test", "--run-attempt", "1",
            "--runner-name", "local-test", "--build-threads", "6",
        ]
        created = subprocess.run(command, check=False, capture_output=True, text=True)
        if created.returncode != 0:
            return False
        attestation_path = stage_dir / "attestation.json"
        attestation = json.loads(attestation_path.read_text(encoding="utf-8"))
        return (
            attestation.get("stage") == "bootchain"
            and attestation.get("status") == "PASS"
            and attestation.get("command_log") == str(command_log.resolve())
            and attestation.get("command_log_sha256") == digest(command_log)
            and len(attestation.get("command_log_sha256", "")) == 64
            and len(attestation.get("artifacts", [])) == 1
        )


BOOTCHAIN_ATTESTATION_ACCEPTS_SHA256 = bootchain_attestation_accepts_command_log_sha256()


def family_override_preserves_early_readonly_armbian_firmware_pin() -> bool:
    fixture = ROOT / "tests/fixtures/mi50-headless/armbian-readonly-firmware-branch-at-3342199060c4d79079e2bca39b31ef089697429a.sh"
    family = ROOT / "armbian/config/sources/families/rockchip-rk3588.conf"
    expected = PINS["MI50_ARMBIAN_FIRMWARE_REF"]
    env = os.environ.copy()
    env["ARMBIAN_FIRMWARE_BRANCH"] = expected
    env["EXPECTED_ARMBIAN_FIRMWARE_BRANCH"] = expected
    env["BRANCH"] = "current"
    result = subprocess.run(
        [
            "bash", "-c",
            'source "$1" && source "$2" && [[ "$ARMBIAN_FIRMWARE_BRANCH" == "$EXPECTED_ARMBIAN_FIRMWARE_BRANCH" ]]',
            "mi50-readonly-pin-test", str(fixture), str(family),
        ],
        env=env, check=False, capture_output=True, text=True,
    )
    return result.returncode == 0


READONLY_ARMBIAN_FIRMWARE_PIN_PRESERVED = (
    family_override_preserves_early_readonly_armbian_firmware_pin()
)


def late_radxa_override_runs_after_orangepi_board_hook() -> bool:
    family = ROOT / "armbian/config/sources/families/rockchip-rk3588.conf"
    with tempfile.TemporaryDirectory(prefix="mi50-rk3588-uboot-hook-test-") as temp:
        root = Path(temp)
        core_family = root / "src/config/sources/families/rockchip-rk3588.conf"
        core_family.parent.mkdir(parents=True)
        core_family.write_text(
            """enable_extension "rkbin-tools"
function prepare_boot_configuration() {
    if [[ "$BOOT_SCENARIO" == "spl-blobs" ]]; then
        declare -g UBOOT_TARGET_MAP="BL31=/rkbin/bl31.elf spl/u-boot-spl.bin u-boot.dtb u-boot.itb;;idbloader.img u-boot.itb"
    else
        declare -g UBOOT_TARGET_MAP="BL31=bl31.elf;;u-boot-rockchip.bin"
    fi
}
function uboot_custom_postprocess() { CORE_POSTPROCESS_RESTORED=yes; }
function write_uboot_platform() { CORE_WRITER_RESTORED=yes; }
function write_uboot_platform_mtd() { CORE_MTD_WRITER_RESTORED=yes; }
""",
            encoding="utf-8",
        )
        script = r"""
set -e
SRC=$1
BOARD=orangepi5-plus
BRANCH=current
BOOTCONFIG=orangepi-5-plus-rk3588_defconfig
BOOT_SCENARIO=spl-blobs
EXTENSION_INIT_COUNT=0
EXTENSIONS_FINALIZED=no
enable_extension() {
    [[ "$EXTENSIONS_FINALIZED" != yes ]] || {
        echo "extension manager was re-entered" >&2
        return 1
    }
    ((EXTENSION_INIT_COUNT += 1))
}
display_alert() { :; }
source "$1/config/sources/families/rockchip-rk3588.conf"
source "$2"
EXTENSIONS_FINALIZED=yes

# Model the pinned Orange Pi board hook: it switches to upstream U-Boot,
# removes the core hooks, and installs its own binman platform writers.
post_family_config__orangepi5plus_use_mainline_uboot() {
    declare -g BOOT_SCENARIO="tpl-blob-atf-mainline"
    declare -g BOOTSOURCE="https://github.com/u-boot/u-boot.git"
    declare -g BOOTBRANCH="tag:v2026.01"
    declare -g UBOOT_TARGET_MAP="BL31=bl31.elf;;u-boot-rockchip.bin u-boot-rockchip-spi.bin"
    unset -f uboot_custom_postprocess write_uboot_platform write_uboot_platform_mtd
    function write_uboot_platform() { BOARD_WRITER_RESTORED=yes; }
    function write_uboot_platform_mtd() { BOARD_MTD_WRITER_RESTORED=yes; }
}
post_family_config__orangepi5plus_use_mainline_uboot

[[ "$BOOTSOURCE" == "https://github.com/u-boot/u-boot.git" ]]
[[ "$BOOTBRANCH" == "tag:v2026.01" ]]
! declare -F uboot_custom_postprocess >/dev/null

post_family_config__900_mi50_restore_pinned_radxa_uboot

[[ "$BOOTSOURCE" == "$EXPECTED_UBOOT_SOURCE" ]]
[[ "$BOOTBRANCH" == "$EXPECTED_UBOOT_REF" ]]
[[ "$BOOT_SCENARIO" == "spl-blobs" ]]
[[ "$BOOTDIR" == "u-boot-orangepi5-plus" ]]
[[ "$UBOOT_TARGET_MAP" == *idbloader.img* ]]
[[ "$UBOOT_TARGET_MAP" == *u-boot.itb* ]]
[[ $(type -t uboot_custom_postprocess) == function ]]
[[ $(type -t write_uboot_platform) == function ]]
[[ $(type -t write_uboot_platform_mtd) == function ]]
[[ "$EXTENSION_INIT_COUNT" == 1 ]]

uboot_custom_postprocess
write_uboot_platform /build /image
write_uboot_platform_mtd /build /dev/mtd0
[[ "${CORE_POSTPROCESS_RESTORED:-}" == yes ]]
[[ "${CORE_WRITER_RESTORED:-}" == yes ]]
[[ "${CORE_MTD_WRITER_RESTORED:-}" == yes ]]
[[ -z "${BOARD_WRITER_RESTORED:-}" ]]
[[ -z "${BOARD_MTD_WRITER_RESTORED:-}" ]]
"""
        env = os.environ.copy()
        env["EXPECTED_UBOOT_SOURCE"] = PINS["MI50_UBOOT_SOURCE_URL"]
        env["EXPECTED_UBOOT_REF"] = PINS["MI50_UBOOT_REF"]
        result = subprocess.run(
            ["bash", "-c", script, "mi50-rk3588-hook-test", str(root / "src"), str(family)],
            env=env, check=False, capture_output=True, text=True,
        )
        return result.returncode == 0


LATE_RADXA_UBOOT_OVERRIDE_PASSES = late_radxa_override_runs_after_orangepi_board_hook()


def prior_family_override_migration_is_hash_pinned() -> bool:
    actual_sha256 = hashlib.sha256(LEGACY_FAMILY_FIXTURE.read_bytes()).hexdigest()
    restore_sha256 = hashlib.sha256(LEGACY_FAMILY_RESTORE_FIXTURE.read_bytes()).hexdigest()
    kernel_builder_sha256 = hashlib.sha256(LEGACY_FAMILY_KERNEL_BUILDER_FIXTURE.read_bytes()).hexdigest()
    migration_call = (
        'stage_file "$FAMILY_SOURCE" "$FAMILY_TARGET" 0644 '
        + LEGACY_FAMILY_SHA256 + " " + LEGACY_FAMILY_RESTORE_SHA256
        + " " + LEGACY_FAMILY_KERNEL_BUILDER_SHA256
    )
    if (
        actual_sha256 != LEGACY_FAMILY_SHA256
        or restore_sha256 != LEGACY_FAMILY_RESTORE_SHA256
        or kernel_builder_sha256 != LEGACY_FAMILY_KERNEL_BUILDER_SHA256
        or LEGACY_FAMILY_KERNEL_BUILDER_COMMIT not in PREPARE
        or migration_call not in PREPARE
        or 'existing_sha256=$(sha256sum "$destination"' not in PREPARE
        or "recognized prior MI50 revision" not in PREPARE
        or "Refusing an existing staged migration temporary" not in PREPARE
        or "BASHPID" not in PREPARE
    ):
        return False

    function_start = PREPARE.find("stage_file() {")
    function_end = PREPARE.find('\n}\n\nlog "Staging', function_start)
    if function_start < 0 or function_end < 0:
        return False
    stage_function = PREPARE[function_start:function_end + 2]

    with tempfile.TemporaryDirectory(prefix="mi50-family-stage-migration-test-") as temp:
        root = Path(temp)
        source = root / "new-family.conf"
        source.write_text(FAMILY, encoding="utf-8")
        shell = (
            'set -e\n'
            'fail() { printf "%s\\n" "$*" >&2; exit 1; }\n'
            'log() { :; }\n'
            + stage_function
            + '\nstage_file "$1" "$2" 0644 "$3" "$4" "$5"\n'
            + 'cmp -s "$1" "$2"\n'
        )
        fixtures = (
            (LEGACY_FAMILY_FIXTURE, LEGACY_FAMILY_SHA256),
            (LEGACY_FAMILY_RESTORE_FIXTURE, LEGACY_FAMILY_RESTORE_SHA256),
            (LEGACY_FAMILY_KERNEL_BUILDER_FIXTURE, LEGACY_FAMILY_KERNEL_BUILDER_SHA256),
        )
        for fixture, expected_sha256 in fixtures:
            fixture_sha256 = hashlib.sha256(fixture.read_bytes()).hexdigest()
            if fixture_sha256 != expected_sha256:
                return False
            destination = root / (fixture.name + ".staged")
            destination.write_bytes(fixture.read_bytes())
            migrated = subprocess.run(
                ["bash", "-c", shell, "mi50-family-migration-test",
                 str(source), str(destination), LEGACY_FAMILY_SHA256,
                 LEGACY_FAMILY_RESTORE_SHA256, LEGACY_FAMILY_KERNEL_BUILDER_SHA256],
                check=False, capture_output=True, text=True,
            )
            if migrated.returncode != 0 or destination.read_bytes() != source.read_bytes():
                return False

        unknown = root / "unknown-staged-family.conf"
        unknown_bytes = b"unrecognized local staged content\n"
        unknown.write_bytes(unknown_bytes)
        rejected = subprocess.run(
            ["bash", "-c", shell, "mi50-family-migration-test",
             str(source), str(unknown), LEGACY_FAMILY_SHA256,
             LEGACY_FAMILY_RESTORE_SHA256, LEGACY_FAMILY_KERNEL_BUILDER_SHA256],
            check=False, capture_output=True, text=True,
        )
        return rejected.returncode != 0 and unknown.read_bytes() == unknown_bytes


PRIOR_FAMILY_MIGRATION_IS_HASH_PINNED = prior_family_override_migration_is_hash_pinned()

def prior_amdgpu_extension_migration_is_hash_pinned() -> bool:
    legacy_fixtures = (
        (
            LEGACY_AMDGPU_EXTENSION_FIXTURE,
            LEGACY_AMDGPU_EXTENSION_SHA256,
            LEGACY_AMDGPU_EXTENSION_COMMIT,
            "pre-TTM",
        ),
        (
            LEGACY_AMDGPU_EXTENSION_TTM_ONLY_FIXTURE,
            LEGACY_AMDGPU_EXTENSION_TTM_ONLY_SHA256,
            LEGACY_AMDGPU_EXTENSION_TTM_ONLY_COMMIT,
            "TTM-only",
        ),
    )
    migration_call = (
        'stage_file "$REPO_ROOT/armbian/extensions/mi50-amdgpu.sh" '
        '"$USERPATCHES/extensions/mi50-amdgpu.sh" 0644 '
        + LEGACY_AMDGPU_EXTENSION_SHA256 + " "
        + LEGACY_AMDGPU_EXTENSION_TTM_ONLY_SHA256
    )
    if (
        any(hashlib.sha256(path.read_bytes()).hexdigest() != expected_sha256
            for path, expected_sha256, _commit, _label in legacy_fixtures)
        or any(len(commit) != 40 or commit not in PREPARE
               for _path, _sha256, commit, _label in legacy_fixtures)
        or migration_call not in PREPARE
        or b"kernel_post_patching__mi50_amdgpu_rebuild_noncoherent_ttm" in LEGACY_AMDGPU_EXTENSION_FIXTURE.read_bytes()
        or b"kernel_post_patching__mi50_amdgpu_rebuild_noncoherent_ttm" not in LEGACY_AMDGPU_EXTENSION_TTM_ONLY_FIXTURE.read_bytes()
        or b"virt_source" in LEGACY_AMDGPU_EXTENSION_TTM_ONLY_FIXTURE.read_bytes()
        or b"device_source" in LEGACY_AMDGPU_EXTENSION_TTM_ONLY_FIXTURE.read_bytes()
        or "kernel_post_patching__mi50_amdgpu_rebuild_noncoherent_ttm" not in EXTENSION
        or "virt_source" not in EXTENSION
        or "device_source" not in EXTENSION
    ):
        return False

    function_start = PREPARE.find("stage_file() {")
    function_end = PREPARE.find('\n}\n\nlog "Staging', function_start)
    if function_start < 0 or function_end < 0:
        return False
    stage_function = PREPARE[function_start:function_end + 2]

    with tempfile.TemporaryDirectory(prefix="mi50-extension-stage-migration-test-") as temp:
        root = Path(temp)
        source = root / "new-mi50-amdgpu.sh"
        source.write_text(EXTENSION, encoding="utf-8")
        shell = (
            'set -e\n'
            'fail() { printf "%s\n" "$*" >&2; exit 1; }\n'
            'log() { :; }\n'
            + stage_function
            + '\nstage_file "$1" "$2" 0644 "$3" "$4"\n'
            + 'cmp -s "$1" "$2"\n'
        )
        for fixture, _expected_sha256, _commit, label in legacy_fixtures:
            destination = root / f"known-{label}-legacy-extension.sh"
            destination.write_bytes(fixture.read_bytes())
            migrated = subprocess.run(
                ["bash", "-c", shell, "mi50-extension-migration-test",
                 str(source), str(destination),
                 LEGACY_AMDGPU_EXTENSION_SHA256,
                 LEGACY_AMDGPU_EXTENSION_TTM_ONLY_SHA256],
                check=False, capture_output=True, text=True,
            )
            if (
                migrated.returncode != 0
                or destination.read_bytes() != source.read_bytes()
                or (destination.stat().st_mode & 0o777) != 0o644
            ):
                return False

        unknown = root / "unknown-staged-extension.sh"
        unknown_bytes = (
            LEGACY_AMDGPU_EXTENSION_TTM_ONLY_FIXTURE.read_bytes()
            + bytes([10]) + b"# unrecognized local modification" + bytes([10])
        )
        unknown.write_bytes(unknown_bytes)
        rejected = subprocess.run(
            ["bash", "-c", shell, "mi50-extension-migration-test",
             str(source), str(unknown),
             LEGACY_AMDGPU_EXTENSION_SHA256,
             LEGACY_AMDGPU_EXTENSION_TTM_ONLY_SHA256],
            check=False, capture_output=True, text=True,
        )
        return rejected.returncode != 0 and unknown.read_bytes() == unknown_bytes

PRIOR_AMDGPU_EXTENSION_MIGRATION_IS_HASH_PINNED = (
    prior_amdgpu_extension_migration_is_hash_pinned()
)


def firmware_cache_evidence_regressions_pass() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_firmware_cache_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load firmware cache audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    armbian_commit = "0fd4fb898218bca0624868aedefa4c1ed87570d3"
    linux_commit = "6569e83cfaab540272bc7ae4a28957a00e9f8d1a"
    framework_hash = "fc71753d4eee560a"
    artifact_tag = "1-SA0fd4-SM6569-Bfc71-R448a"
    pins = {
        "MI50_ARMBIAN_FIRMWARE_COMMIT": armbian_commit,
        "MI50_ARMBIAN_FIRMWARE_REF": f"commit:{armbian_commit}",
        "MI50_ARMBIAN_FIRMWARE_SOURCE_URL": "https://github.com/armbian/firmware.git",
        "MI50_LINUX_FIRMWARE_COMMIT": linux_commit,
        "MI50_LINUX_FIRMWARE_REF": "tag:20261224",
        "MI50_LINUX_FIRMWARE_SOURCE_URL": "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git",
    }
    digest = "4d2f92dc922c5f4af72a0c0cbacd2971e03c986414968bb4a9fa7164765f954f"
    log = f"""
ARMBIAN_FIRMWARE_BRANCH=commit:{armbian_commit}
MAINLINE_FIRMWARE_BRANCH=tag:20261224
Fetching SHA1 of 'commit' '{armbian_commit}' [https://github.com/armbian/firmware]
SHA1 of commit {armbian_commit}
SHA1 of tag 20261224 [ '{linux_commit}' from {pins["MI50_LINUX_FIRMWARE_SOURCE_URL"]} ]
Getting ORAS manifest [ ORAS manifest from ghcr.io/armbian/os/armbian-firmware-full:{artifact_tag} ]
Artifact is available in remote cache [ ghcr.io/armbian/os/armbian-firmware-full:{artifact_tag} - 'armbian-firmware-full - {artifact_tag} - Armbian firmware git revision "{armbian_commit}" - Mainline firmware git revision "{linux_commit}" - framework bash hash "{framework_hash}" - type: deb' ]
Pulled [registry] ghcr.io/armbian/os/armbian-firmware-full:{artifact_tag}
Digest: sha256:{digest}
artifact obtained from remote cache: armbian-firmware-full {artifact_tag}
"""
    valid = module.firmware_cache_command_log_evidence(log, pins, artifact_tag)
    wrong_sha = "f" * 40
    bad_revision = log.replace(
        f'Mainline firmware git revision "{linux_commit}"',
        f'Mainline firmware git revision "{wrong_sha}"',
    )
    invalid = module.firmware_cache_command_log_evidence(bad_revision, pins, artifact_tag)
    wrong_tag = module.firmware_cache_command_log_evidence(
        log, pins, "1-SA0000-SM0000-B00000-R448a"
    )
    missing_cache = module.firmware_cache_command_log_evidence(
        log.replace("Artifact is available in remote cache", "Artifact is unavailable in remote cache"),
        pins,
        artifact_tag,
    )
    return (
        valid["valid"]
        and valid["oci_manifest_digest"] == f"sha256:{digest}"
        and not invalid["valid"]
        and not wrong_tag["valid"]
        and not missing_cache["valid"]
    )


FIRMWARE_CACHE_EVIDENCE_PASSES = firmware_cache_evidence_regressions_pass()


def vega20_source_audit_regression() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit_source_test", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load component audit source helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    virt_source = """\\
#include <linux/pci.h>
u16 pci_command = 0;
int pci_command_status;
pci_command_status = pci_read_config_word(adev->pdev, PCI_COMMAND, &pci_command);
!!(pci_command & PCI_COMMAND_MEMORY)
!!(pci_command & PCI_COMMAND_MASTER)
"SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]=0x%08x all_ones=%u VF=%u IOV=%u PCI_COMMAND_status=%d PCI_COMMAND=0x%04x Mem=%u BusMaster=%u BAR0={start=0x%llx,end=0x%llx,flags=0x%lx} BAR2={start=0x%llx,end=0x%llx,flags=0x%lx} BAR5={start=0x%llx,end=0x%llx,flags=0x%lx}\\n"
reg == 0xffffffffU
!!(reg & 1)
!!(reg & 0x80000000)
pci_resource_start(adev->pdev, 0)
pci_resource_end(adev->pdev, 0)
pci_resource_flags(adev->pdev, 0)
pci_resource_start(adev->pdev, 2)
pci_resource_end(adev->pdev, 2)
pci_resource_flags(adev->pdev, 2)
pci_resource_start(adev->pdev, 5)
pci_resource_end(adev->pdev, 5)
pci_resource_flags(adev->pdev, 5)
"""
    device_source = """\\
if (adev->asic_type == CHIP_VEGA20)
"MCBP diagnostic: parameter=%d detected_vf=%u enabled=%u\\n"
amdgpu_mcbp
amdgpu_sriov_vf(adev)
adev->gfx.mcbp
"""
    evidence = module.vega20_diagnostic_source_evidence(virt_source, device_source)
    missing_bar = module.vega20_diagnostic_source_evidence(
        virt_source.replace("pci_resource_flags(adev->pdev, 5)", "pci_resource_flags(adev->pdev, 4)"),
        device_source,
    )
    missing_mcbp = module.vega20_diagnostic_source_evidence(
        virt_source, device_source.replace("amdgpu_mcbp", "missing_parameter")
    )
    return (
        all(evidence.values())
        and not missing_bar["bar_resource_windows"]
        and not missing_mcbp["mcbp_decision"]
    )


VEGA20_SOURCE_AUDIT_REGRESSION = vega20_source_audit_regression()


def patched_amdgpu_source_invalidation_regression() -> bool:
    """Run the real extension hook and prove all patched sources invalidate stale objects."""
    sources = {
        "amdgpu_ttm.c": "if (caching == ttm_cached && !dev_is_dma_coherent(adev->dev))",
        "amdgpu_virt.c": "SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]",
        "amdgpu_device.c": "MCBP diagnostic: parameter=%d detected_vf=%u enabled=%u",
    }
    with tempfile.TemporaryDirectory(prefix="mi50-amdgpu-object-invalidation-test-") as temp:
        root = Path(temp) / "drivers/gpu/drm/amd/amdgpu"
        root.mkdir(parents=True)
        original = {}
        objects = []
        for name, marker in sources.items():
            source = root / name
            source.write_text(marker + "\n", encoding="utf-8")
            original[source] = source.read_bytes()
            obj = root / (source.stem + ".o")
            obj.write_bytes(b"pre-patch object fixture")
            os.utime(source, ns=(1_600_000_000_000_000_000, 1_600_000_000_000_000_000))
            os.utime(obj, ns=(1_500_000_000_000_000_000, 1_500_000_000_000_000_000))
            objects.append((source, obj))

        hook = r"""
source "$1"
display_alert() { :; }
exit_with_error() { printf '%s\n' "$*" >&2; exit 1; }
kernel_work_dir="$2"
PATCH_ONLY=no
CREATE_PATCHES=no
kernel_post_patching__mi50_amdgpu_rebuild_noncoherent_ttm
"""
        kernel_root = Path(temp) / "kernel-work"
        kernel_amdgpu = kernel_root / "drivers/gpu/drm/amd/amdgpu"
        kernel_amdgpu.mkdir(parents=True)
        for source, _ in objects:
            target = kernel_amdgpu / source.name
            target.write_bytes(source.read_bytes())
            os.utime(target, ns=(1_600_000_000_000_000_000, 1_600_000_000_000_000_000))
        kernel_objects = []
        for source, obj in objects:
            target_obj = kernel_amdgpu / obj.name
            target_obj.write_bytes(obj.read_bytes())
            os.utime(target_obj, ns=(1_500_000_000_000_000_000, 1_500_000_000_000_000_000))
            kernel_objects.append((kernel_amdgpu / source.name, target_obj))

        extension = ROOT / "armbian/extensions/mi50-amdgpu.sh"
        subprocess.run(
            ["bash", "-c", hook, "mi50-hook-test", str(extension), str(kernel_root)],
            check=True, capture_output=True, text=True,
        )
        invalidated = all(source.stat().st_mtime_ns > obj.stat().st_mtime_ns
                         for source, obj in kernel_objects)
        sources_unchanged = all(
            source.read_bytes() == original[Path(temp) / "drivers/gpu/drm/amd/amdgpu" / source.name]
            for source, _ in kernel_objects
        )

        after_hook = tuple(source.stat().st_mtime_ns for source, _ in kernel_objects)
        skip_hook = hook.replace("PATCH_ONLY=no", "PATCH_ONLY=yes")
        subprocess.run(
            ["bash", "-c", skip_hook, "mi50-hook-test", str(extension), str(kernel_root)],
            check=True, capture_output=True, text=True,
        )
        patch_only_skips = after_hook == tuple(
            source.stat().st_mtime_ns for source, _ in kernel_objects
        )
        return invalidated and sources_unchanged and patch_only_skips


PATCHED_AMDGPU_INVALIDATION_REGRESSION = patched_amdgpu_source_invalidation_regression()


def kernel_object_freshness_regression() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit_object_freshness", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load component audit object-freshness helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-kernel-object-freshness-test-") as temp:
        root = Path(temp)
        source = root / "amdgpu_virt.c"
        obj = root / "amdgpu_virt.o"
        source.write_text("patched source", encoding="utf-8")
        obj.write_bytes(b"compiled object")
        os.utime(source, ns=(2_000_000_000, 2_000_000_000))
        os.utime(obj, ns=(1_999_999_999, 1_999_999_999))
        stale_rejected = not module.object_is_newer_than_source(obj, source)
        os.utime(obj, ns=(2_000_000_001, 2_000_000_001))
        fresh_accepted = module.object_is_newer_than_source(obj, source)
        link = root / "amdgpu_virt-link.o"
        link.symlink_to(obj)
        symlink_rejected = not module.object_is_newer_than_source(link, source)
        return stale_rejected and fresh_accepted and symlink_rejected


KERNEL_OBJECT_FRESHNESS_REGRESSION = kernel_object_freshness_regression()


checks = {
    "all source SHA pins are immutable": all(
        re.fullmatch(r"[0-9a-f]{40}", PINS[key])
        for key in (
            "MI50_ARMBIAN_FRAMEWORK_COMMIT",
            "MI50_KERNEL_SOURCE_COMMIT",
            "MI50_UBOOT_COMMIT",
            "MI50_RKBIN_COMMIT",
            "MI50_ARMBIAN_FIRMWARE_COMMIT",
            "MI50_LINUX_FIRMWARE_COMMIT",
        )
    ),
    "U-Boot source resolves to Radxa's configured branch": (
        PINS["MI50_UBOOT_SOURCE_URL"] == "https://github.com/radxa/u-boot.git"
        and PINS["MI50_UBOOT_REF"] == "commit:" + PINS["MI50_UBOOT_COMMIT"]
    ),
    "late MI50 hook overrides Orange Pi mainline U-Boot and restores SPL packaging": (
        LATE_RADXA_UBOOT_OVERRIDE_PASSES
        and "post_family_config__900_mi50_restore_pinned_radxa_uboot" in FAMILY
        and "rk3588-u-boot-post-family-hook" in AUDIT
        and "rk3588-u-boot-spl-blobs-scenario" in AUDIT
    ),
    "family override migration accepts only the exact prior committed file": (
        PRIOR_FAMILY_MIGRATION_IS_HASH_PINNED
    ),
    "MI50 extension migration accepts only known byte-exact prior revisions": (
        PRIOR_AMDGPU_EXTENSION_MIGRATION_IS_HASH_PINNED
    ),
    "Armbian readonly firmware ref is passed through the early CLI and not redeclared by the family override": (
        READONLY_ARMBIAN_FIRMWARE_PIN_PRESERVED
        and "ARMBIAN_FIRMWARE_BRANCH" in PREPARE
        and "readonly" in PREPARE
        and "verify_armbian_firmware_cli_pin" in AUDIT
    ),
    "Linux firmware tag and commit are both audited": (
        PINS["MI50_LINUX_FIRMWARE_REF"] in FAMILY
        and PINS["MI50_LINUX_FIRMWARE_COMMIT"] in PINS_PATH.read_text()
        and "linux_firmware_commit" in AUDIT
    ),
    "kernel bootchain and firmware commands pass readonly Armbian firmware pin as CLI parameter": (
        COMPONENT.count('ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF"') == 3
    ),
    "final image command passes readonly Armbian firmware pin and validated thread budget": (
        'ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF"' in IMAGE
        and 'CPUTHREADS="$BUILD_THREADS" ./compile.sh mi50-bringup' in IMAGE
        and "BUILD_THREADS=6" in IMAGE
        and "MI50_BUILD_THREADS" in IMAGE
        and "build_threads" in IMAGE
    ),
    "component and image builds enforce at least six available logical CPUs": (
        COMPONENT.count('CPUTHREADS="$BUILD_THREADS" ./compile.sh') == 3
        and "BUILD_THREADS=6" in COMPONENT
        and '"$BUILD_THREADS" -ge 6' in COMPONENT
        and 'getconf _NPROCESSORS_ONLN' in COMPONENT
        and 'CLEAN_OVERRIDE=$(printenv MI50_ARMBIAN_BUILD_ROOT' in COMPONENT
        and 'CLEAN_OVERRIDE=$(printenv MI50_ARMBIAN_BUILD_ROOT' in IMAGE
    ),
    "kernel stage bypasses stale package cache, preserves prior artifacts, and rejects stale package timestamps": (
        "PREFER_DOCKER=yes ARTIFACT_IGNORE_CACHE=yes" in COMPONENT
        and "prebuild-cache-manifest.tsv" in COMPONENT
        and "cp -a --reflink=auto" in COMPONENT
        and "kernel-artifact-built-after-stage-start" in AUDIT
        and COMPONENT_ARTIFACT_FRESHNESS_REGRESSION
    ),
    "bootchain bypasses Armbian package caches and rejects stale U-Boot packages": (
        "PREFER_DOCKER=yes ARTIFACT_IGNORE_CACHE=yes" in BOOTCHAIN_COMMAND
        and "u-boot-artifact-built-after-stage-start" in AUDIT
        and "artifact_is_newer_than_marker(package, build_start_marker)" in AUDIT
        and COMPONENT_ARTIFACT_FRESHNESS_REGRESSION
        and "self.armbian_uboot_checkout_from_command_log(" in AUDIT
    ),
    "firmware bypasses Armbian package caches and rejects stale full-firmware packages": (
        "PREFER_DOCKER=yes ARTIFACT_IGNORE_CACHE=yes" in FIRMWARE_COMMAND
        and "firmware-artifact-built-after-stage-start" in AUDIT
        and "artifact_is_newer_than_marker(package, build_start_marker)" in AUDIT
        and COMPONENT_ARTIFACT_FRESHNESS_REGRESSION
        and "./compile.sh firmware-full" in FIRMWARE_COMMAND
        and '"firmware-package-source-contract"' in AUDIT
        and '"armbian_archive_uses_fetched_commit"' in AUDIT
        and '"linux_firmware_installs_from_pinned_checkout"' in AUDIT
    ),
    "component audit and attestation bind thread count and builder revision": (
        '"--build-threads", type=int, required=True' in AUDIT
        and '"--builder-commit", required=True' in AUDIT
        and 'audit.details["build_threads"] = args.build_threads' in AUDIT
        and 'audit.details["builder_commit"] = args.builder_commit' in AUDIT
        and 'audit.details["auditor_commit"] = audit.git_commit(audit.repo_root)' in AUDIT
        and '--build-threads "$BUILD_THREADS"' in COMPONENT
        and '--builder-commit "$REPO_SHA"' in COMPONENT
        and "attest-mi50-bringup-component.py" in COMPONENT
        and '"builder_commit": args.builder_commit' in ATTEST
        and '"auditor_commit": auditor_commit' in ATTEST
        and '"build_threads": args.build_threads' in ATTEST
        and "minimum_threads = 4 if stage == \"kernel\" else 6" in GATES
        and 'audit.get("details", {}).get("build_threads") != build_threads' in GATES
        and 'audit.get("details", {}).get("builder_commit") != builder_commit' in GATES
        and 'audit.get("details", {}).get("auditor_commit") != auditor_commit' in GATES
    ),
    "resumed stages separate platform source identity from current runner commit": (
        "MI50_BUILD_SOURCE_COMMIT" in LOCAL
        and "BUILD_SOURCE_SHA" in COMPONENT
        and "BUILD_SOURCE_SHA" in IMAGE
        and '"builder_commit": os.environ["REPO_SHA"]' in IMAGE
        and 'attestation.get("audit_report", "")' in IMAGE
    ),
    "recovered component attestation helper hashes evidence and refuses overwrite": (
        RECOVERED_ATTESTATION_IS_FAIL_CLOSED
        and "auditor_commit" in ATTEST
        and "O_EXCL" in ATTEST
        and "--build-threads" in COMPONENT
        and "attest-mi50-bringup-component.py" in COMPONENT
    ),
    "bootchain attestation accepts and records a full SHA-256 command-log digest": (
        BOOTCHAIN_ATTESTATION_ACCEPTS_SHA256
        and "def full_sha256(value: str)" in ATTEST
        and 'full_sha256(command_log_digest)' in ATTEST
    ),
    "component auditor verifies the readonly firmware pin from Armbian's CLI log": (
        AUDIT.count("self.verify_armbian_firmware_cli_pin(pins, build_log)") == 3
        and '"rk3588-armbian-firmware-cli-source-pin"' in AUDIT
    ),
    "audit discovers nested Armbian kernel source worktrees": NESTED_WORKTREE_FOUND,
    "audit finds Armbian bare-cache linked worktrees without origin and binds exact HEAD/common directory": ARMBIAN_LINKED_WORKTREE_FOUND,
    "bootchain audit selects the exact U-Boot worktree named by BOOTSOURCEDIR and compile log when duplicate heads exist": (
        BOOTCHAIN_SELECTED_WORKTREE_FROM_COMMAND_LOG
        and "expected_checkout" in AUDIT
        and "u-boot-build-source-selection" in AUDIT
        and "command_log_sha256" in AUDIT
    ),
    "bootchain audit binds Armbian standalone rkbin cache, exact commit, ref contract, and installation log": (
        ARMBIAN_RKBIN_SOURCE_FOUND
        and "armbian_rkbin_checkout_from_command_log" in AUDIT
        and "rkbin-build-source-selection" in AUDIT
        and "rkbin-source-url-contract" in AUDIT
        and "rkbin-tool-installed-commit" in AUDIT
    ),
    "rkbin audit strips ANSI CSI from a parsing copy and preserves raw command evidence": (
        ARMBIAN_RKBIN_SOURCE_FOUND
        and "strip_ansi_csi(raw_log_text)" in AUDIT
        and "raw_log_text = command_log.read_text" in AUDIT
    ),
    "bootchain audit parses scenario, BL31 and U-Boot markers from ANSI-colored command.log": (
        BOOTCHAIN_COMMAND_LOG_MARKERS_FOUND
        and "bootchain_command_log_evidence(raw_command_log_text, pins)" in AUDIT
        and "Compiling\\s+u-boot" in AUDIT
    ),
    "bootchain audit verifies the exact pinned DDR bytes at the Rockchip IDB init-data offset": (
        RK3588_DDR_IDBLOADER_PAYLOAD_FOUND
        and "rk3588_idbloader_contains_ddr_blob(image_data, ddr_blob_data)" in AUDIT
        and "RK3588_IDBLOADER_INIT_DATA_OFFSET" in AUDIT
    ),
    "Git ownership exceptions are scoped to individual audit commands": "safe.directory=" in AUDIT and "git_at" in AUDIT,
    "audit accepts Armbian firmware commits when do_checkout=no": ARMBIAN_FIRMWARE_OBJECT_FOUND,
    "kernel audit binds the pinned stable URL through the pinned Armbian framework and family config": (
        "kernel-source-framework-selection" in AUDIT
        and "MAINLINE_KERNEL_SOURCE" in AUDIT
        and "kernel-source-framework-selection" in IMAGE
        and "KERNEL_FETCH_MARKER" not in IMAGE
    ),
    "kernel audit verifies staged GTT patch hashes, final source markers, reverse-check, and TTM compilation log": (
        "gtt-patch-applied-to-kernel-source" in AUDIT
        and 'self.repo_root / "patches" / patch_filename' in AUDIT
        and 'self.build_root / "userpatches/kernel/archive"' in AUDIT
        and "source_patch_sha256 == staged_patch_sha256" in AUDIT
        and "gtt_source_markers_present" in AUDIT
        and '[\"apply\", \"--reverse\", \"--check\", str(staged_patch_path)]' in AUDIT
        and "gtt-patch-in-log" in AUDIT
        and "amdgpu-ttm-compile-in-log" in AUDIT
        and '--command-log "$STAGE_DIR/command.log"' in COMPONENT
    ),
    "Armbian post-patching hook invalidates all three MI50-patched AMDGPU objects without deleting cache data": (
        PATCHED_AMDGPU_INVALIDATION_REGRESSION
        and "function kernel_post_patching__mi50_amdgpu_rebuild_noncoherent_ttm()" in EXTENSION
        and 'grep -Fq "if (caching == ttm_cached && !dev_is_dma_coherent(adev->dev))"' in EXTENSION
        and 'grep -Fq "SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]"' in EXTENSION
        and 'grep -Fq "MCBP diagnostic: parameter=%d detected_vf=%u enabled=%u"' in EXTENSION
        and 'touch -- "${ttm_source}" "${virt_source}" "${device_source}"' in EXTENSION
        and "PATCH_ONLY" in EXTENSION
    ),
    "kernel audit rejects stale Vega20 diagnostic object files by source mtime": (
        KERNEL_OBJECT_FRESHNESS_REGRESSION
        and "def object_is_newer_than_source" in AUDIT
        and "and virt_object_rebuilt" in AUDIT
        and "and device_object_rebuilt" in AUDIT
        and "newer_than_patched_source" in AUDIT
    ),
    "kernel audit verifies Vega20 VF/BAR/MCBP source markers after later Armbian patch series": (
        VEGA20_SOURCE_AUDIT_REGRESSION
        and "def vega20_diagnostic_source_evidence" in AUDIT
        and "final_source_evidence=diagnostic_source_evidence" in AUDIT
        and '["apply", "--reverse", "--check", str(diagnostic_staged_patch)]' not in AUDIT
        and "vega20-sriov-diagnostic-patch-in-log" in AUDIT
        and "vega20-sriov-diagnostic-objects-in-log" in AUDIT
        and "amdgpu_virt.o" in AUDIT
        and "amdgpu_device.o" in AUDIT
    ),
    "headless preparation stages and hashes the diagnostic kernel patch and PCI helper": (
        "patches/0002-amdgpu-log-vega20-sriov-detection.patch" in PREPARE
        and "scripts/mi50-bringup-pci.py" in PREPARE
        and "staged_kernel_patches_sha256" in PREPARE
        and "mi50-bringup-pci.py" in PREPARE
    ),
    "target customizer installs the PCI/VBIOS diagnostic helper": (
        '"$OVERLAY/mi50-bringup-pci.py"' in CUSTOMIZER
        and "/usr/local/lib/mi50-bringup/mi50-bringup-pci.py" in CUSTOMIZER
    ),
    "PCI helper decodes the Linux ReBAR mask with bit 8 for 256MiB": (
        'int(raw.removeprefix("0x").removeprefix("0X"), 16)' in PCI_HELPER
        and "mask & (1 << 8)" in PCI_HELPER
        and '"size_selector_for_256mib": 8' in PCI_HELPER
    ),
    "PCI helper reads only the cached AMDGPU VBIOS and never enables PCI ROM or resizes BARs": (
        "amdgpu_vbios" in PCI_HELPER
        and '"no_pci_rom_enable_write": True' in PCI_HELPER
        and '"no_bar_resize_write": True' in PCI_HELPER
        and 'os.open(resource_path, os.O_RDONLY' in PCI_HELPER
    ),
    "PCI helper mounts debugfs read-only only and has no writable fallback": (
        "ensure_debugfs_readonly" in PCI_HELPER
        and '["mount", "-t", "debugfs", "-o", "ro", "debugfs"' in PCI_HELPER
        and "No read/write mount fallback is attempted" in PCI_HELPER
        and "fixture-root; mount not attempted" in PCI_HELPER
    ),
    "cached VBIOS debugfs reader uses bounded content reads, not inode size": (
        "read_debugfs_blob" in PCI_HELPER
        and "stream.read(max_bytes + 1)" in PCI_HELPER
        and '"reported_inode_size_bytes"' in PCI_HELPER
        and '"actual_read_size_bytes"' in PCI_HELPER
        and "if size <= 0" not in PCI_HELPER
    ),
    "collector syncs the PCI/kernel baseline before check/runtime and BAR5 probes": (
        "This is the critical baseline checkpoint" in COLLECTOR
        and COLLECTOR.index("persist()", COLLECTOR.index("This is the critical baseline checkpoint")) < COLLECTOR.index('[str(check_script)]', COLLECTOR.index("This is the critical baseline checkpoint"))
        and COLLECTOR.index('["probe-bar5"', COLLECTOR.index("This is the critical baseline checkpoint")) > COLLECTOR.index('["rocminfo"]', COLLECTOR.index("This is the critical baseline checkpoint"))
        and "sync_report(run_dir, output_root)" in COLLECTOR
    ),
    "hardware documentation records correct ReBAR mask and selector semantics": (
        "bit 8" in HARDWARE_DOCS and "selector" in HARDWARE_DOCS and "bit 3" not in HARDWARE_DOCS
    ),
    "kernel artifact discovery follows current Armbian output paths": (
        "output/packages-hashed" in AUDIT
        and "output/debs" in AUDIT
    ),
    "Debian package inspection runs in Docker without host dpkg-deb prerequisites": (
        '"docker", "run", "--rm", "--network", "none"' in AUDIT
        and 'self.docker_image, "dpkg-deb"' in AUDIT
        and "host_package_tools_required" in AUDIT
        and "dpkg-deb" not in LOCAL
        and "for cmd in git python3 dpkg-deb" not in COMPONENT
    ),
    "final image consumes attested kernel audit checks instead of brittle log markers": (
        "KERNEL_AUDIT" in IMAGE
        and "gtt-patch-applied-to-kernel-source" in IMAGE
        and "amdgpu-ttm-compile-in-log" in IMAGE
    ),
    "final image uses the already-audited kernel-stage log": (
        "$RUN_DIR/kernel/armbian-build.log" in IMAGE
        and "KERNEL_STAGE_LOG_ANS" in IMAGE
    ),
    "firmware audit checks the pinned Armbian archive and Linux firmware install source contract": (
        '"firmware-package-source-contract"' in AUDIT
        and '"armbian_archive_uses_fetched_commit"' in AUDIT
        and '"linux_firmware_installs_from_pinned_checkout"' in AUDIT
        and "firmware-deb.sh" in AUDIT
    ),
    "firmware pin audit uses verified FETCH_HEAD metadata for local builds and immutable manifest checks for cache builds": (
        FIRMWARE_PIN_EVIDENCE_REGRESSION
        and "source_pin_evidence = firmware_source_pin_evidence(" in AUDIT
        and '"firmware-pin-in-build-evidence"' in AUDIT
    ),
    "firmware remote-cache provenance validates source commits, framework hash, artifact tag and OCI digest": (
        FIRMWARE_CACHE_EVIDENCE_PASSES
        and "firmware_cache_command_log_evidence" in AUDIT
        and '"manifest_source_revisions"' in AUDIT
        and '"oci_manifest_digest"' in AUDIT
    ),
    "firmware command.log is bound by audit, attestation and stage gate": (
        'self.details["command_log_path"]' in AUDIT
        and 'self.details["command_log_sha256"]' in AUDIT
        and 'if stage in {"bootchain", "firmware"}:' in ATTEST
        and 'if stage in {"bootchain", "firmware"}:' in GATES
    ),
    "firmware cache and source-checkout provenance paths remain distinct and fail closed": (
        "verified-remote-oci-cache" in AUDIT
        and "local-source-checkout" in AUDIT
        and "local-fetched-git-object" in AUDIT
        and "Firmware source cache is partial" in AUDIT
        and "find_firmware_git_source_from_fetch_log" in AUDIT
        and "FETCH_HEAD" in AUDIT
        and "firmware-package-source-contract" in AUDIT
    ),
    'source lookup recursively searches .git worktrees': 'rglob(".git")' in AUDIT,
    "kernel bootchain and firmware stages each run their own audit": (
        '--stage "$STAGE"' in COMPONENT and "audit-mi50-bringup-component.py" in COMPONENT
    ),
    "component stages require prior passing attestations": (
        'bootchain) REQUIRED_STAGES=kernel' in COMPONENT
        and 'firmware) REQUIRED_STAGES=kernel,bootchain' in COMPONENT
        and "verify-mi50-bringup-stage-gates.py" in COMPONENT
    ),
    "gate verifier binds report, source pins, runner, log and package hashes": all(
        token in GATES for token in (
            "audit_report_sha256", "source_pins_sha256",
            "runner_fingerprint_sha256", "build_log_sha256",
            "artifact SHA-256 mismatch", "component_status",
        )
    ),
    "final image builder requires all three component gates": (
        "verify-mi50-bringup-stage-gates.py" in IMAGE and "kernel,bootchain,firmware" in IMAGE
    ),
    "final image manifest validates canonical firmware source repositories": (
        "armbian_firmware_repository" in VERIFY and "linux_firmware_repository" in VERIFY
    ),
    "local launcher pulls a clean, exact source snapshot and reads committed pins": (
        'git ls-remote "$REPO_URL" "refs/heads/$SOURCE_REF"' in LOCAL
        and 'checkout --detach "$SOURCE_SHA"' in LOCAL
        and 'source "$REPO_ROOT/armbian/config/mi50-bringup-source-pins.env"' in LOCAL
        and 'MI50_KERNEL_SOURCE_COMMIT' in LOCAL
    ),
    "local launcher gates on exact-commit standard CI before building or resuming": (
        "actions/workflows/ci.yml/runs" in LOCAL
        and "verify-mi50-headless-ci-evidence.py" in LOCAL
        and "Headless MI50" not in LOCAL
        and "MI50_CI_EVIDENCE_PATH" in LOCAL
        and '"$SOURCE_SHA" "$SOURCE_REF"' in LOCAL
    ),
    "local resume validates and preserves the retained kernel stage without rebuilding it": (
        "--resume" in LOCAL
        and "MI50_RESUME_RUN_DIR" in LOCAL
        and "MI50_RESUME_RUN_ID" in LOCAL
        and "MI50_RESUME_RUN_ATTEMPT" in LOCAL
        and "RESUME_ARMBIAN_BUILD_ROOT" in LOCAL
        and "--resume requires MI50_ARMBIAN_BUILD_ROOT" in LOCAL
        and "EXPECTED_RUN_NAME=\"$RUN_ID-$RUN_ATTEMPT-$BUILD_SOURCE_SHA\"" in LOCAL
        and '--stages kernel' in LOCAL
        and "Stage 1/4: reusing the previously built and attested Linux kernel artifact." in LOCAL
        and 'for stage in bootchain firmware image' in LOCAL
        and 'CI_EVIDENCE_PATH="$CI_EVIDENCE_DIR/$RUN_ID-$SOURCE_SHA.json"' in LOCAL
    ),
    "Docker .tmp patch applies and reverses with standard git apply against the pinned Armbian excerpt": DOCKER_TMP_PATCH_ROUNDTRIP,
    "fresh MI50 builds retain 120 GiB while explicit validated cache reuse permits 80 GiB": (
        "MIN_FREE_GIB=120" in LOCAL
        and "MIN_FREE_GIB=80" in LOCAL
        and "MI50_ARMBIAN_BUILD_ROOT" in LOCAL
        and "Existing output is not accepted as stage evidence" in LOCAL
    ),
    "Armbian cache reuse is bound to exact origin, framework SHA, clean tracked tree and non-empty cache": all(
        token in LOCAL for token in (
            'remote get-url origin', 'https://github.com/armbian/build.git',
            'rev-parse HEAD', 'MI50_ARMBIAN_FRAMEWORK_COMMIT',
            'status --porcelain --untracked-files=no',
            'find "$ARMBIAN_REUSE_ROOT/cache"',
            'mountpoint -q "$ARMBIAN_REUSE_ROOT/.tmp"',
        )
    ),
    "external containerd path is checked against the live dockerd-selected daemon": (
        "inspect-containerd-root.py" in (ROOT / "scripts/mi50-docker-storage.sh").read_text()
        and "active_root" in (ROOT / "scripts/mi50-docker-storage.sh").read_text()
    ),
    "CI evidence requires ARM64 QEMU, AMDGPU TTM, and Resolute customizer": all(
        name in CI_EVIDENCE for name in (
            "MI50 discovery, KFD ABI and Resolute support paths (ARM64 QEMU)",
            "Compile patched AMDGPU TTM object (Linux v6.18, arm64)",
            "Execute image customizer on Ubuntu Resolute ARM64",
        )
    ),
    "gfx906 CI is explicitly not required for the ROCm-free headless image": (
        "gfx906 compile workflow is not required" in LOCAL_COMPACT and "excludes ROCm userspace" in LOCAL_COMPACT
    ),
    "free-CI evidence verifier regression is part of standard CI": (
        "tests/test-mi50-headless-ci-evidence.py" in CI_WORKFLOW
        and "scripts/verify-mi50-headless-ci-evidence.py" in CI_WORKFLOW
    ),
    "local launcher sequences the four audited Armbian stages": (
        LOCAL.index('component.sh" kernel') < LOCAL.index('component.sh" bootchain')
        < LOCAL.index('component.sh" firmware') < LOCAL.index('bringup-image.sh" image')
    ),
    "image manifest binds CI evidence by source SHA and file digest": (
        "MI50_CI_EVIDENCE_PATH" in IMAGE
        and "free_ci_evidence" in IMAGE
        and "ci-evidence.json" in IMAGE
    ),
    "local launcher is non-publishing and does not require a hosted runner": (
        "gh release create" not in LOCAL
        and "ubicloud" not in LOCAL.lower()
        and "runs-on:" not in LOCAL
        and "mi50-image-builder" not in LOCAL
    ),
    "docs describe the one-shot local headless build and retained CI evidence": (
        "run-mi50-headless-bringup-local.sh" in DOCS
        and "CI evidence" in DOCS
        and "no reusable" in DOCS.lower()
        and "no release" in DOCS.lower()
        and "rkbin-tools" in DOCS
    ),
}
failed = []
for label, ok in checks.items():
    print(("PASS" if ok else "FAIL") + ": " + label)
    if not ok:
        failed.append(label)
if failed:
    raise SystemExit("Headless MI50 pipeline contract failed: " + "; ".join(failed))
