#!/usr/bin/env python3
"""Create a hash-bound attestation for an already completed MI50 component audit."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sys

AUDIT_SCHEMA = "mi50-bringup-component-audit-v2"
ATTESTATION_SCHEMA = "mi50-bringup-stage-attestation-v1"
STAGES = {"kernel", "bootchain", "firmware"}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def contained(path: Path, directory: Path) -> bool:
    try:
        path.resolve().relative_to(directory.resolve())
        return True
    except ValueError:
        return False


def full_sha(value: str) -> bool:
    """Validate a full 40-character Git object ID."""
    return bool(re.fullmatch(r"[0-9a-f]{40}", value))


def full_sha256(value: str) -> bool:
    """Validate a full 64-character SHA-256 hex digest."""
    return bool(re.fullmatch(r"[0-9a-f]{64}", value))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage-dir", type=Path, required=True)
    parser.add_argument("--audit-report", required=True, help="Report filename or path below --stage-dir")
    parser.add_argument("--build-log", default="armbian-build.log", help="Build-log filename or path below --stage-dir")
    parser.add_argument("--repo-commit", required=True, help="Original MI50 platform source commit")
    parser.add_argument("--builder-commit", required=True, help="Commit containing the component runner")
    parser.add_argument("--armbian-commit", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--run-attempt", default="1")
    parser.add_argument("--runner-name", required=True)
    parser.add_argument("--build-threads", type=int, required=True)
    args = parser.parse_args()

    if args.build_threads < 1:
        parser.error("--build-threads must be positive")
    for name in ("repo_commit", "builder_commit", "armbian_commit"):
        if not full_sha(getattr(args, name)):
            parser.error(f"--{name.replace('_', '-')} must be a full 40-character SHA")
    if not args.run_id or not re.fullmatch(r"[A-Za-z0-9._-]+", args.run_id):
        parser.error("--run-id contains unsupported characters")
    if not args.run_attempt.isdigit():
        parser.error("--run-attempt must be a non-negative integer")
    if not args.runner_name.strip():
        parser.error("--runner-name must be non-empty")

    stage_dir = args.stage_dir
    if stage_dir.is_symlink() or not stage_dir.is_dir():
        raise SystemExit(f"stage directory is missing or symlinked: {stage_dir}")
    stage_dir = stage_dir.resolve()

    def stage_file(value: str) -> Path:
        candidate = Path(value)
        if not candidate.is_absolute():
            candidate = stage_dir / candidate
        if candidate.is_symlink() or not candidate.is_file() or not contained(candidate, stage_dir):
            raise SystemExit(f"stage evidence is missing, symlinked, or outside its stage directory: {candidate}")
        return candidate.resolve()

    report_path = stage_file(args.audit_report)
    build_log = stage_file(args.build_log)
    attestation_path = stage_dir / "attestation.json"
    if attestation_path.exists() or attestation_path.is_symlink():
        raise SystemExit(f"refusing to overwrite existing attestation: {attestation_path}")

    report = json.loads(report_path.read_text(encoding="utf-8"))
    stage = report.get("stage")
    if stage not in STAGES:
        raise SystemExit(f"unsupported or missing audit stage: {stage!r}")
    expected = {
        "schema": AUDIT_SCHEMA,
        "stage": stage,
        "component_status": "PASS",
        "repo_commit": args.repo_commit,
        "armbian_commit": args.armbian_commit,
        "run_id": args.run_id,
    }
    for key, value in expected.items():
        if report.get(key) != value:
            raise SystemExit(f"audit report {key} mismatch: expected {value!r}, found {report.get(key)!r}")

    checks = report.get("checks", [])
    failed = [item.get("id", "?") for item in checks if item.get("status") != "PASS"]
    if not checks or failed:
        raise SystemExit(f"audit report contains failed or missing checks: {failed}")

    details = report.get("details", {})
    if details.get("build_threads") != args.build_threads:
        raise SystemExit("audit report build_threads does not match the requested attestation")
    if details.get("builder_commit") != args.builder_commit:
        raise SystemExit("audit report builder_commit does not match the requested attestation")
    auditor_commit = details.get("auditor_commit")
    if not isinstance(auditor_commit, str) or not full_sha(auditor_commit):
        raise SystemExit("audit report does not contain a valid auditor_commit")

    command_log_path: Path | None = None
    command_log_sha256: str | None = None
    if stage in {"bootchain", "firmware"}:
        command_log_value = details.get("command_log_path")
        command_log_digest = details.get("command_log_sha256")
        if not isinstance(command_log_value, str) or not isinstance(command_log_digest, str) or not full_sha256(command_log_digest):
            raise SystemExit(f"{stage} audit report does not contain a valid command-log path and SHA-256")
        command_log_path = Path(command_log_value)
        if command_log_path.is_symlink() or not command_log_path.is_file() or not contained(command_log_path, stage_dir):
            raise SystemExit(f"{stage} command log is missing, symlinked, or outside its stage directory")
        command_log_sha256 = sha256(command_log_path)
        if command_log_sha256 != command_log_digest:
            raise SystemExit(f"{stage} command log changed since the component audit")

    machine_id_path = Path("/etc/machine-id")
    machine_id = machine_id_path.read_text(encoding="ascii").strip()
    if not machine_id:
        raise SystemExit("/etc/machine-id is empty")
    pins_file = Path(__file__).resolve().parents[1] / "armbian/config/mi50-bringup-source-pins.env"
    if not pins_file.is_file():
        raise SystemExit(f"source-pin manifest is missing: {pins_file}")

    artifact_records = []
    artifacts = report.get("artifacts", [])
    if not artifacts:
        raise SystemExit("audit report does not record any build artifacts")
    for item in artifacts:
        artifact_path = Path(item.get("path", ""))
        if not artifact_path.is_file() or artifact_path.is_symlink():
            raise SystemExit(f"audited artifact is missing or symlinked: {artifact_path}")
        actual_sha = sha256(artifact_path)
        actual_size = artifact_path.stat().st_size
        if actual_sha != item.get("sha256") or actual_size != item.get("size_bytes"):
            raise SystemExit(f"audited artifact changed since the audit: {artifact_path}")
        artifact_records.append({
            "kind": item["kind"],
            "path": str(artifact_path.resolve()),
            "filename": artifact_path.name,
            "size_bytes": actual_size,
            "sha256": actual_sha,
        })

    attestation = {
        "schema": ATTESTATION_SCHEMA,
        "stage": stage,
        "status": "PASS",
        "run_id": args.run_id,
        "run_attempt": args.run_attempt,
        "runner_name": args.runner_name,
        "runner_fingerprint_sha256": hashlib.sha256(machine_id.encode("ascii")).hexdigest(),
        "mi50_arm_commit": args.repo_commit,
        "builder_commit": args.builder_commit,
        "auditor_commit": auditor_commit,
        "armbian_commit": args.armbian_commit,
        "source_pins_sha256": sha256(pins_file),
        "build_threads": args.build_threads,
        "audit_report": str(report_path),
        "audit_report_sha256": sha256(report_path),
        "build_log": str(build_log),
        "build_log_sha256": sha256(build_log),
        **(
            {"command_log": str(command_log_path.resolve()), "command_log_sha256": command_log_sha256}
            if command_log_path is not None else {}
        ),
        "artifacts": artifact_records,
    }
    payload = (json.dumps(attestation, indent=2) + "\n").encode("utf-8")
    descriptor = os.open(attestation_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(payload)
        stream.flush()
        os.fsync(stream.fileno())
    print(json.dumps({
        "stage": stage,
        "status": "PASS",
        "attestation": str(attestation_path),
        "build_threads": args.build_threads,
        "builder_commit": args.builder_commit,
        "auditor_commit": auditor_commit,
        "artifact_count": len(artifact_records),
    }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
