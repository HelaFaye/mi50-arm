#!/usr/bin/env python3
"""Static contract tests for the staged MI50 headless image pipeline."""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PINS_PATH = ROOT / "armbian/config/mi50-bringup-source-pins.env"
PINS = dict(
    line.split("=", 1)
    for line in PINS_PATH.read_text(encoding="utf-8").splitlines()
    if line and not line.startswith("#")
)
FAMILY = (ROOT / "armbian/config/sources/families/rockchip-rk3588.conf").read_text()
PREPARE = (ROOT / "scripts/prepare-mi50-bringup-image.sh").read_text()
AUDIT = (ROOT / "scripts/audit-mi50-bringup-component.py").read_text()
COMPONENT = (ROOT / "scripts/ci-build-mi50-bringup-component.sh").read_text()
GATES = (ROOT / "scripts/verify-mi50-bringup-stage-gates.py").read_text()
IMAGE = (ROOT / "scripts/ci-build-mi50-bringup-image.sh").read_text()
VERIFY = (ROOT / "scripts/verify-mi50-bringup-image.sh").read_text()
WORKFLOW = (ROOT / ".github/workflows/mi50-headless-bringup.yml").read_text()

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
    "Armbian firmware ref is actually selected by the board profile": (
        'declare -g ARMBIAN_FIRMWARE_BRANCH="' + PINS["MI50_ARMBIAN_FIRMWARE_REF"] + '"' in FAMILY
        and "ARMBIAN_FIRMWARE_BRANCH" in PREPARE
        and "rk3588-armbian-firmware-source-pin" in AUDIT
    ),
    "Linux firmware tag and commit are both audited": (
        PINS["MI50_LINUX_FIRMWARE_REF"] in FAMILY
        and PINS["MI50_LINUX_FIRMWARE_COMMIT"] in PINS_PATH.read_text()
        and "linux_firmware_commit" in AUDIT
    ),
    "component command pins full firmware explicitly despite no-board CLI mode": (
        'ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF"' in COMPONENT
        and 'MAINLINE_FIRMWARE_BRANCH="$MI50_LINUX_FIRMWARE_REF"' in COMPONENT
    ),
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
    "workflow uses built-in runner identity without unsupported runner context expressions": (
        "runner.name" not in WORKFLOW
        and "printenv RUNNER_NAME" in COMPONENT
    ),
    "workflow is manual-only, sequential, and non-publishing": (
        "workflow_dispatch:" in WORKFLOW
        and "pull_request:" not in WORKFLOW
        and "build_bootchain:" in WORKFLOW
        and "build_firmware:" in WORKFLOW
        and "needs: build_kernel" in WORKFLOW
        and "needs: build_bootchain" in WORKFLOW
        and "contents: read" in WORKFLOW
        and "gh release create" not in WORKFLOW
    ),
}
failed = []
for label, ok in checks.items():
    print(("PASS" if ok else "FAIL") + ": " + label)
    if not ok:
        failed.append(label)
if failed:
    raise SystemExit("Headless MI50 pipeline contract failed: " + "; ".join(failed))
