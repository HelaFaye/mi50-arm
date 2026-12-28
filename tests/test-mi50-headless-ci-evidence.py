#!/usr/bin/env python3
"""Regression tests for exact-commit standard-CI evidence consumed by local builds."""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/verify-mi50-headless-ci-evidence.py"
SHA = "a" * 40
BRANCH = "main"
RUN_ID = 12345
JOB_NAMES = (
    "checks",
    "MI50 discovery, KFD ABI and Resolute support paths (ARM64 QEMU)",
    "Compile patched AMDGPU TTM object (Linux v6.18, arm64)",
    "Execute image customizer on Ubuntu Resolute ARM64",
)


def make_inputs(directory: Path) -> tuple[Path, Path, Path]:
    run = {
        "id": RUN_ID,
        "run_number": 7,
        "run_attempt": 1,
        "head_sha": SHA,
        "head_branch": BRANCH,
        "event": "push",
        "status": "completed",
        "conclusion": "success",
        "created_at": "2026-12-27T10:00:00Z",
        "html_url": "https://github.com/HelaFaye/mi50-arm/actions/runs/12345",
    }
    jobs = {
        "jobs": [
            {
                "id": index,
                "run_id": RUN_ID,
                "head_sha": SHA,
                "name": name,
                "status": "completed",
                "conclusion": "success",
                "html_url": f"https://github.com/HelaFaye/mi50-arm/actions/runs/12345/job/{index}",
            }
            for index, name in enumerate(JOB_NAMES, start=100)
        ]
    }
    run_path = directory / "run.json"
    jobs_path = directory / "jobs.json"
    output_path = directory / "evidence.json"
    run_path.write_text(json.dumps(run), encoding="utf-8")
    jobs_path.write_text(json.dumps(jobs), encoding="utf-8")
    return run_path, jobs_path, output_path


def invoke(run_path: Path, jobs_path: Path, output_path: Path, sha: str = SHA) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable,
            str(SCRIPT),
            "--run-json", str(run_path),
            "--jobs-json", str(jobs_path),
            "--expected-sha", sha,
            "--expected-branch", BRANCH,
            "--output", str(output_path),
        ],
        check=False,
        capture_output=True,
        text=True,
    )


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="mi50-ci-evidence-test-") as temporary:
        root = Path(temporary)
        run_path, jobs_path, output_path = make_inputs(root)

        passed = invoke(run_path, jobs_path, output_path)
        assert passed.returncode == 0, passed.stderr
        evidence = json.loads(output_path.read_text(encoding="utf-8"))
        assert evidence["head_sha"] == SHA
        assert evidence["workflow"]["run_id"] == RUN_ID
        assert len(evidence["required_jobs"]) == len(JOB_NAMES)
        assert evidence["binary_artifacts_reused"] is False
        print("PASS: exact-commit successful standard CI is normalized as build evidence")

        wrong_sha = invoke(run_path, jobs_path, root / "wrong-sha.json", "b" * 40)
        assert wrong_sha.returncode != 0 and "head SHA" in wrong_sha.stderr
        print("PASS: evidence from a different source commit is rejected")

        run = json.loads(run_path.read_text(encoding="utf-8"))
        run["status"] = "in_progress"
        run["conclusion"] = None
        run_path.write_text(json.dumps(run), encoding="utf-8")
        pending = invoke(run_path, jobs_path, root / "pending.json")
        assert pending.returncode != 0 and "finish successfully" in pending.stderr
        print("PASS: pending standard CI cannot authorize the local build")

        run["status"] = "completed"
        run["conclusion"] = "success"
        run_path.write_text(json.dumps(run), encoding="utf-8")
        jobs = json.loads(jobs_path.read_text(encoding="utf-8"))
        jobs["jobs"][1]["conclusion"] = "failure"
        jobs_path.write_text(json.dumps(jobs), encoding="utf-8")
        failed_job = invoke(run_path, jobs_path, root / "failed-job.json")
        assert failed_job.returncode != 0 and "is not successful" in failed_job.stderr
        print("PASS: a failed required ARM64/QEMU/TTM/customizer job is rejected")

        jobs["jobs"][1]["conclusion"] = "success"
        jobs["jobs"][1]["head_sha"] = "c" * 40
        jobs_path.write_text(json.dumps(jobs), encoding="utf-8")
        mismatched_job = invoke(run_path, jobs_path, root / "mismatched-job.json")
        assert mismatched_job.returncode != 0 and "missing required jobs" in mismatched_job.stderr
        print("PASS: jobs from another head SHA cannot be reused")

        jobs["jobs"][1]["head_sha"] = SHA
        jobs_path.write_text(json.dumps(jobs), encoding="utf-8")
        overwrite = invoke(run_path, jobs_path, output_path)
        assert overwrite.returncode != 0 and "refusing to overwrite" in overwrite.stderr
        print("PASS: existing evidence files are never overwritten")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
