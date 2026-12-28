#!/usr/bin/env python3
"""Fail-closed validation of sequential MI50 bring-up component attestations."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import sys

ORDER = ("kernel", "bootchain", "firmware")
ATTESTATION_SCHEMA = "mi50-bringup-stage-attestation-v1"
AUDIT_SCHEMA = "mi50-bringup-component-audit-v2"


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def inside(path: Path, root: Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
        return True
    except ValueError:
        return False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--stages", required=True, help="Comma-separated ordered stage list")
    parser.add_argument("--repo-commit", required=True)
    parser.add_argument("--armbian-commit", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--run-attempt", required=True)
    parser.add_argument("--runner-name", required=True)
    args = parser.parse_args()

    requested = tuple(args.stages.split(","))
    expected = tuple(stage for stage in ORDER if stage in requested)
    if not requested or requested != expected or len(set(requested)) != len(requested):
        raise SystemExit(f"stages must be an ordered subset of {ORDER}; found {requested!r}")
    root = args.run_dir.resolve()
    if not root.is_dir() or args.run_dir.is_symlink():
        raise SystemExit(f"run directory missing or symlinked: {args.run_dir}")

    machine_id = Path("/etc/machine-id").read_text(encoding="ascii").strip()
    if not machine_id:
        raise SystemExit("/etc/machine-id is empty")
    runner_fingerprint = hashlib.sha256(machine_id.encode("ascii")).hexdigest()
    repo_root = Path(__file__).resolve().parents[1]
    pin_file = repo_root / "armbian/config/mi50-bringup-source-pins.env"
    pins_sha = sha256(pin_file)

    for stage in requested:
        stage_dir = root / stage
        attestation_path = stage_dir / "attestation.json"
        if not attestation_path.is_file() or attestation_path.is_symlink():
            raise SystemExit(f"{stage}: attestation missing or symlinked")
        attestation = json.loads(attestation_path.read_text(encoding="utf-8"))
        checks = {
            "schema": (attestation.get("schema"), ATTESTATION_SCHEMA),
            "stage": (attestation.get("stage"), stage),
            "status": (attestation.get("status"), "PASS"),
            "run_id": (str(attestation.get("run_id")), str(args.run_id)),
            "run_attempt": (str(attestation.get("run_attempt")), str(args.run_attempt)),
            "runner_name": (attestation.get("runner_name"), args.runner_name),
            "runner_fingerprint_sha256": (attestation.get("runner_fingerprint_sha256"), runner_fingerprint),
            "mi50_arm_commit": (attestation.get("mi50_arm_commit"), args.repo_commit),
            "armbian_commit": (attestation.get("armbian_commit"), args.armbian_commit),
            "source_pins_sha256": (attestation.get("source_pins_sha256"), pins_sha),
        }
        for key, (actual, wanted) in checks.items():
            if actual != wanted:
                raise SystemExit(f"{stage}: {key} mismatch: expected {wanted!r}, found {actual!r}")

        # The already-completed initial kernel build is retained at four
        # threads; all subsequent local component builds require six or more.
        build_threads = attestation.get("build_threads")
        minimum_threads = 4 if stage == "kernel" else 6
        if isinstance(build_threads, bool) or not isinstance(build_threads, int) or build_threads < minimum_threads:
            raise SystemExit(
                f"{stage}: build_threads must be an integer >= {minimum_threads}; found {build_threads!r}"
            )

        audit_path = Path(attestation.get("audit_report", ""))
        if not audit_path.is_file() or not inside(audit_path, stage_dir):
            raise SystemExit(f"{stage}: audit report missing or outside its stage directory")
        if sha256(audit_path) != attestation.get("audit_report_sha256"):
            raise SystemExit(f"{stage}: audit report SHA-256 mismatch")
        audit = json.loads(audit_path.read_text(encoding="utf-8"))
        if audit.get("schema") != AUDIT_SCHEMA or audit.get("stage") != stage:
            raise SystemExit(f"{stage}: audit report schema/stage mismatch")
        if audit.get("component_status") != "PASS":
            raise SystemExit(f"{stage}: component audit is not PASS")
        if audit.get("details", {}).get("build_threads") != build_threads:
            raise SystemExit(f"{stage}: audit/attestation build thread count mismatch")
        builder_commit = attestation.get("builder_commit")
        if not isinstance(builder_commit, str) or len(builder_commit) != 40 or any(ch not in "0123456789abcdef" for ch in builder_commit):
            raise SystemExit(f"{stage}: builder_commit must be a full 40-character commit SHA")
        if audit.get("details", {}).get("builder_commit") != builder_commit:
            raise SystemExit(f"{stage}: audit/attestation builder commit mismatch")
        auditor_commit = attestation.get("auditor_commit")
        if not isinstance(auditor_commit, str) or len(auditor_commit) != 40 or any(ch not in "0123456789abcdef" for ch in auditor_commit):
            raise SystemExit(f"{stage}: auditor_commit must be a full 40-character commit SHA")
        if audit.get("details", {}).get("auditor_commit") != auditor_commit:
            raise SystemExit(f"{stage}: audit/attestation auditor commit mismatch")
        if audit.get("repo_commit") != args.repo_commit or audit.get("armbian_commit") != args.armbian_commit:
            raise SystemExit(f"{stage}: audit report source commit mismatch")
        if str(audit.get("run_id")) != str(args.run_id):
            raise SystemExit(f"{stage}: audit run ID mismatch")
        failed = [item.get("id", "?") for item in audit.get("checks", []) if item.get("status") != "PASS"]
        if not audit.get("checks") or failed:
            raise SystemExit(f"{stage}: audit contains failed or missing checks: {failed}")

        log_path = Path(attestation.get("build_log", ""))
        if not log_path.is_file() or not inside(log_path, stage_dir):
            raise SystemExit(f"{stage}: retained Armbian build log missing or outside stage directory")
        if sha256(log_path) != attestation.get("build_log_sha256"):
            raise SystemExit(f"{stage}: build log SHA-256 mismatch")

        if stage in {"bootchain", "firmware"}:
            command_log_path = Path(attestation.get("command_log", ""))
            if not command_log_path.is_file() or command_log_path.is_symlink() or not inside(command_log_path, stage_dir):
                raise SystemExit(f"{stage}: raw command log missing, symlinked, or outside its stage directory")
            command_log_sha256 = attestation.get("command_log_sha256")
            if sha256(command_log_path) != command_log_sha256:
                raise SystemExit(f"{stage}: raw command log SHA-256 mismatch")
            if (
                audit.get("details", {}).get("command_log_path") != str(command_log_path.resolve())
                or audit.get("details", {}).get("command_log_sha256") != command_log_sha256
            ):
                raise SystemExit(f"{stage}: command log evidence differs between audit and attestation")

        audit_artifacts = audit.get("artifacts", [])
        attested_artifacts = attestation.get("artifacts", [])
        if not audit_artifacts or len(audit_artifacts) != len(attested_artifacts):
            raise SystemExit(f"{stage}: artifact attestation count mismatch")
        for audit_item, recorded in zip(audit_artifacts, attested_artifacts, strict=True):
            artifact_path = Path(recorded.get("path", ""))
            if not artifact_path.is_file():
                raise SystemExit(f"{stage}: artifact missing: {artifact_path}")
            actual_sha = sha256(artifact_path)
            if actual_sha != recorded.get("sha256") or actual_sha != audit_item.get("sha256"):
                raise SystemExit(f"{stage}: artifact SHA-256 mismatch: {artifact_path}")
            if artifact_path.stat().st_size != recorded.get("size_bytes"):
                raise SystemExit(f"{stage}: artifact size mismatch: {artifact_path}")
            if recorded.get("kind") != audit_item.get("kind"):
                raise SystemExit(f"{stage}: artifact kind mismatch")
        print(f"PASS: {stage} audit, source pins, runner identity, log and artifact hashes")

    print(f"PASS: all required component gates validated for run {args.run_id}/{args.run_attempt}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
