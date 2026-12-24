#!/usr/bin/env python3
"""Fail-closed verification of Armbian's noninteractive kernel patch report."""

from __future__ import annotations

import argparse
import re
from pathlib import Path

ANSI_ESCAPE = re.compile(
    r"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1B\\))"
)

RETIRED_PATCHES = (
    "general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex",
    "rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling",
    "rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector",
)

FAILURE_PATTERNS = (
    (re.compile(r"\bFAILED\s*:", re.IGNORECASE), "an individual patch reported FAILED"),
    (re.compile(r"\bProblem with\b.*\bpatch\b", re.IGNORECASE), "a patch application raised an error"),
    (re.compile(r"\bFailed to apply\s+[1-9][0-9]*\s+patch(?:es)?\b", re.IGNORECASE), "the patcher reported failed patches"),
    (re.compile(r"Summary of failed patches", re.IGNORECASE), "the patcher emitted its failed-patch summary"),
    (re.compile(r"(?m)^\s*[1-9][0-9]*\s+with problems\b", re.IGNORECASE), "the patch summary reports patches with problems"),
    (re.compile(r"No changes detected!", re.IGNORECASE), "the interactive patch-authoring loop was entered"),
    (re.compile(r"Press\s+<ENTER>\s+after you are done", re.IGNORECASE), "the interactive patch-authoring prompt was entered"),
)


def validate_log_text(
    content: str,
    *,
    family_config: str,
    kernel_source: str,
) -> list[str]:
    """Return all missing success markers and detected patch failures."""
    normalized = ANSI_ESCAPE.sub("", content)
    lines = normalized.splitlines()
    errors: list[str] = []

    if not any(
        "Sourcing family configuration" in line and family_config in line
        for line in lines
    ):
        errors.append(f"Armbian did not source family configuration {family_config}")

    if f"KERNELBRANCH='{kernel_source}'" not in normalized:
        errors.append(f"Armbian did not select pinned kernel source {kernel_source}")

    # Armbian 3342199 removed the patches that the MI50 build used to shadow
    # or repair; a log that still applies them comes from the wrong stack.
    for retired in RETIRED_PATCHES:
        if retired in normalized:
            errors.append(f"Armbian patch log applies retired patch {retired}")

    for family in ("general-can-4", "general-can-5", "general-can-6"):
        if family not in normalized:
            errors.append(f"Armbian patch log does not retain {family}")

    # Both markers are emitted only after kernel_main_patching() returns and
    # PATCH_ONLY=yes stops kernel.sh before any kernel compilation.
    if "PATCH_ONLY is set, stopping." not in normalized:
        errors.append("Armbian did not prove that patch-only mode stopped before compilation")
    if "Done patching kernel" not in normalized:
        errors.append("Armbian did not report successful completion of the patch command")

    for pattern, description in FAILURE_PATTERNS:
        if pattern.search(normalized):
            errors.append(f"Armbian patch log contains a failure indicator: {description}")

    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--family-config", required=True)
    parser.add_argument("--kernel-source", required=True)
    args = parser.parse_args()

    try:
        content = args.log.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        parser.error(f"cannot read Armbian patch log {args.log}: {exc}")

    errors = validate_log_text(
        content,
        family_config=args.family_config,
        kernel_source=args.kernel_source,
    )
    if errors:
        for error in errors:
            print(f"ERROR: {error}")
        return 1

    print(f"PASS: validated noninteractive Armbian patch log: {args.log}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
