#!/usr/bin/env python3
"""Regression tests for fail-closed Armbian kernel patch-log verification."""

from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
CHECKER_PATH = ROOT / "scripts/verify-armbian-kernel-patch-log.py"
SPEC = spec_from_file_location("verify_armbian_kernel_patch_log", CHECKER_PATH)
assert SPEC is not None and SPEC.loader is not None
CHECKER = module_from_spec(SPEC)
SPEC.loader.exec_module(CHECKER)

FAMILY_CONFIG = "userpatches/config/sources/families/rockchip-rk3588.conf"
KERNEL_SOURCE = "commit:18432203ad73e7a43af5a25973d8c8f0746a8121"

VALID_LOG = f"""\
Sourcing family configuration {FAMILY_CONFIG}
KERNELBRANCH='{KERNEL_SOURCE}'
Applying general-can-4 patch series
Applying general-can-5 patch series
Applying general-can-6 patch series
PATCH_ONLY is set, stopping.
Done patching kernel
"""


def validate(content: str) -> list[str]:
    return CHECKER.validate_log_text(
        content,
        family_config=FAMILY_CONFIG,
        kernel_source=KERNEL_SOURCE,
    )


class ArmbianPatchLogTests(unittest.TestCase):
    def test_accepts_complete_successful_patch_only_report(self):
        self.assertEqual(validate(VALID_LOG), [])

    def test_strips_ansi_sequences_before_checking(self):
        colored = VALID_LOG.replace(
            "Done patching kernel",
            "\x1b[1;32mDone patching kernel\x1b[0m",
        )
        self.assertEqual(validate(colored), [])

    def test_rejects_individual_patch_failure_even_with_success_exit_markers(self):
        errors = validate(VALID_LOG + "-> 2/9: example.patch - FAILED: hunk failed\n")
        self.assertTrue(any("FAILED" in error for error in errors))

    def test_rejects_patcher_failed_summary(self):
        errors = validate(VALID_LOG + "Summary of failed patches\n")
        self.assertTrue(any("failed-patch summary" in error for error in errors))

    def test_rejects_problem_count(self):
        errors = validate(VALID_LOG + "2 with problems\n")
        self.assertTrue(any("patches with problems" in error for error in errors))

    def test_rejects_interactive_authoring_loop(self):
        errors = validate(
            VALID_LOG
            + "No changes detected! [ No changes in the working tree ]\n"
            + "Press <ENTER> after you are done\n"
        )
        self.assertTrue(any("interactive patch-authoring" in error for error in errors))
        self.assertTrue(any("interactive patch-authoring prompt" in error for error in errors))

    def test_rejects_retired_can_and_hdmi_patches(self):
        for retired in CHECKER.RETIRED_PATCHES:
            errors = validate(VALID_LOG + f"-> 9/9: {retired}.patch\n")
            self.assertTrue(any(retired in error for error in errors), retired)

    def test_rejects_missing_patch_only_completion_marker(self):
        incomplete = VALID_LOG.replace("PATCH_ONLY is set, stopping.\n", "")
        errors = validate(incomplete)
        self.assertTrue(any("patch-only mode stopped" in error for error in errors))


if __name__ == "__main__":
    unittest.main(verbosity=2)
