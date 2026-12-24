#!/usr/bin/env python3
"""Regression tests for MI50 ROCm prefix provenance and legacy compatibility."""
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = spec_from_file_location("mi50_prefix_provenance", ROOT / "scripts/mi50-prefix-provenance.py")
assert SPEC is not None and SPEC.loader is not None
PROVENANCE = module_from_spec(SPEC)
SPEC.loader.exec_module(PROVENANCE)

LEGACY_LABEL = "/run/media/example/Carbide/platform/mi50-arm"
ROCM_VERSION = "6.3.3"
ARMBIAN_REF = "3342199060c4d79079e2bca39b31ef089697429a"


class PrefixProvenanceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "source"
        (self.root / "scripts").mkdir(parents=True)
        (self.root / "patches").mkdir()
        (self.root / "scripts/build-rocm-arm64-cross.sh").write_text(
            "PATCHES=(patches/z.patch patches/a.patch)\n", encoding="utf-8")
        (self.root / "patches/a.patch").write_text("patch-a\n", encoding="utf-8")
        (self.root / "patches/z.patch").write_text("patch-z\n", encoding="utf-8")

    def legacy_manifest(self, **overrides):
        values = {
            "ROCM_VER": ROCM_VERSION,
            "PREFIX_INPUTS_SHA": PROVENANCE.prefix_inputs_sha_v1(self.root, LEGACY_LABEL),
            "MI50_REPO_SHA": PROVENANCE.LEGACY_MI50_REPO_SHA,
            "ARMBIAN_REF": ARMBIAN_REF,
        }
        values.update(overrides)
        return "".join(f"{key}={value}\n" for key, value in values.items())

    def test_v2_digest_is_independent_of_checkout_path(self):
        other = Path(self.root.parent) / "other"
        for directory in ("scripts", "patches"):
            (other / directory).mkdir(parents=True)
        for relative in ("scripts/build-rocm-arm64-cross.sh", "patches/a.patch", "patches/z.patch"):
            (other / relative).write_bytes((self.root / relative).read_bytes())
        self.assertEqual(PROVENANCE.prefix_inputs_sha_v2(self.root),
                         PROVENANCE.prefix_inputs_sha_v2(other))

    def test_v2_manifest_is_accepted_without_legacy_path_label(self):
        digest = PROVENANCE.prefix_inputs_sha_v2(self.root)
        manifest = (f"ROCM_VER={ROCM_VERSION}\nPREFIX_INPUTS_SHA_VERSION=2\n"
                    f"PREFIX_INPUTS_SHA={digest}\nMI50_REPO_SHA={'1' * 40}\n"
                    f"ARMBIAN_REF={ARMBIAN_REF}\n")
        result = PROVENANCE.verify_manifest(
            manifest, self.root, expected_rocm_version=ROCM_VERSION,
            expected_armbian_ref=ARMBIAN_REF)
        self.assertEqual(result["version"], "v2")
        self.assertEqual(result["digest"], digest)

    def v2_manifest(self, armbian_ref):
        digest = PROVENANCE.prefix_inputs_sha_v2(self.root)
        return (f"ROCM_VER={ROCM_VERSION}\nPREFIX_INPUTS_SHA_VERSION=2\n"
                f"PREFIX_INPUTS_SHA={digest}\nMI50_REPO_SHA={'1' * 40}\n"
                f"ARMBIAN_REF={armbian_ref}\n")

    def test_prefix_from_the_exact_prior_framework_ref_is_reused_and_reported(self):
        prior = "db15c9ea657a9723dfb62d0c862d17a33987d12a"
        self.assertIn(prior, PROVENANCE.PRIOR_ARMBIAN_REFS)
        self.assertNotEqual(prior, ARMBIAN_REF)
        result = PROVENANCE.verify_manifest(
            self.v2_manifest(prior), self.root, expected_rocm_version=ROCM_VERSION,
            expected_armbian_ref=ARMBIAN_REF)
        self.assertEqual(result["armbian_ref"], prior)
        self.assertEqual(result["version"], "v2")

    def test_prior_framework_ref_does_not_excuse_changed_build_inputs(self):
        manifest = self.v2_manifest("db15c9ea657a9723dfb62d0c862d17a33987d12a")
        (self.root / "patches/a.patch").write_text("changed\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            PROVENANCE.verify_manifest(
                manifest, self.root, expected_rocm_version=ROCM_VERSION,
                expected_armbian_ref=ARMBIAN_REF)

    def test_unrecognized_framework_ref_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "Armbian ref mismatch"):
            PROVENANCE.verify_manifest(
                self.v2_manifest("2" * 40), self.root, expected_rocm_version=ROCM_VERSION,
                expected_armbian_ref=ARMBIAN_REF)

    def test_exact_historical_v1_manifest_is_accepted(self):
        result = PROVENANCE.verify_manifest(
            self.legacy_manifest(), self.root, expected_rocm_version=ROCM_VERSION,
            expected_armbian_ref=ARMBIAN_REF, legacy_source_label=LEGACY_LABEL)
        self.assertEqual(result["version"], "legacy-v1")
        self.assertEqual(result["source_sha"], PROVENANCE.LEGACY_MI50_REPO_SHA)

    def test_unversioned_manifest_without_historical_label_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "requires the validated Carbide"):
            PROVENANCE.verify_manifest(
                self.legacy_manifest(), self.root, expected_rocm_version=ROCM_VERSION,
                expected_armbian_ref=ARMBIAN_REF)

    def test_legacy_label_must_be_the_carbide_submodule_path(self):
        with self.assertRaisesRegex(ValueError, "must end in"):
            PROVENANCE.prefix_inputs_sha_v1(self.root, "/tmp/mi50-arm")

    def test_legacy_manifest_must_name_the_original_source_commit(self):
        with self.assertRaisesRegex(ValueError, "accepted only from original MI50 source"):
            PROVENANCE.verify_manifest(
                self.legacy_manifest(MI50_REPO_SHA="1" * 40), self.root,
                expected_rocm_version=ROCM_VERSION, expected_armbian_ref=ARMBIAN_REF,
                legacy_source_label=LEGACY_LABEL)

    def test_legacy_manifest_rejects_changed_build_inputs(self):
        manifest = self.legacy_manifest()
        (self.root / "patches/a.patch").write_text("changed\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            PROVENANCE.verify_manifest(
                manifest, self.root, expected_rocm_version=ROCM_VERSION,
                expected_armbian_ref=ARMBIAN_REF, legacy_source_label=LEGACY_LABEL)

    def test_version_mismatch_and_duplicate_manifest_keys_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "Armbian ref mismatch"):
            PROVENANCE.verify_manifest(
                self.legacy_manifest(), self.root, expected_rocm_version=ROCM_VERSION,
                expected_armbian_ref="0" * 40, legacy_source_label=LEGACY_LABEL)
        with self.assertRaisesRegex(ValueError, "duplicate manifest key"):
            PROVENANCE.verify_manifest(
                self.legacy_manifest() + f"ROCM_VER={ROCM_VERSION}\n", self.root,
                expected_rocm_version=ROCM_VERSION, expected_armbian_ref=ARMBIAN_REF,
                legacy_source_label=LEGACY_LABEL)

    def test_unknown_digest_format_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "unsupported PREFIX_INPUTS_SHA_VERSION"):
            PROVENANCE.verify_manifest(
                self.legacy_manifest(PREFIX_INPUTS_SHA_VERSION="3"), self.root,
                expected_rocm_version=ROCM_VERSION, expected_armbian_ref=ARMBIAN_REF,
                legacy_source_label=LEGACY_LABEL)


if __name__ == "__main__":
    unittest.main(verbosity=2)
