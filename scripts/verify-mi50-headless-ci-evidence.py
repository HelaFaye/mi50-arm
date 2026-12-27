#!/usr/bin/env python3
"""Verify exact-commit free-CI evidence for the local MI50 headless image build."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

REQUIRED_JOBS = (
    "checks",
    "MI50 discovery, KFD ABI and Resolute support paths (ARM64 QEMU)",
    "Compile patched AMDGPU TTM object (Linux v6.18, arm64)",
    "Execute image customizer on Ubuntu Resolute ARM64",
)


def load_json(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"cannot read JSON input {path}: {exc}") from exc
    if not isinstance(value, dict):
        raise SystemExit(f"expected a JSON object in {path}")
    return value


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-json", required=True, type=Path)
    parser.add_argument("--jobs-json", required=True, type=Path)
    parser.add_argument("--expected-sha", required=True)
    parser.add_argument("--expected-branch", required=True)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    run = load_json(args.run_json)
    jobs_data = load_json(args.jobs_json)
    if run.get("head_sha") != args.expected_sha:
        raise SystemExit("standard CI head SHA does not match the local source checkout")
    if run.get("head_branch") != args.expected_branch or run.get("event") != "push":
        raise SystemExit("standard CI run is not a push for the selected source branch")
    if run.get("status") != "completed" or run.get("conclusion") != "success":
        raise SystemExit(
            "standard CI must finish successfully before the local image build "
            f"(status={run.get('status')!r}, conclusion={run.get('conclusion')!r})"
        )

    raw_jobs = jobs_data.get("jobs")
    if not isinstance(raw_jobs, list):
        raise SystemExit("standard CI jobs response is missing its jobs array")

    by_name: dict[str, dict] = {}
    run_id = run.get("id")
    for job in raw_jobs:
        if not isinstance(job, dict):
            continue
        if job.get("run_id") != run_id or job.get("head_sha") != args.expected_sha:
            continue
        name = job.get("name")
        if isinstance(name, str):
            by_name[name] = job

    missing = [name for name in REQUIRED_JOBS if name not in by_name]
    if missing:
        raise SystemExit("standard CI is missing required jobs: " + ", ".join(missing))

    evidence_jobs = []
    for name in REQUIRED_JOBS:
        job = by_name[name]
        if job.get("status") != "completed" or job.get("conclusion") != "success":
            raise SystemExit(
                f"required CI job {name!r} is not successful "
                f"(status={job.get('status')!r}, conclusion={job.get('conclusion')!r})"
            )
        evidence_jobs.append(
            {
                "name": name,
                "job_id": job.get("id"),
                "status": job.get("status"),
                "conclusion": job.get("conclusion"),
                "url": job.get("html_url"),
            }
        )

    evidence = {
        "schema": "mi50-headless-free-ci-evidence-v1",
        "repository": "HelaFaye/mi50-arm",
        "branch": args.expected_branch,
        "head_sha": args.expected_sha,
        "workflow": {
            "file": ".github/workflows/ci.yml",
            "run_id": run_id,
            "run_number": run.get("run_number"),
            "run_attempt": run.get("run_attempt"),
            "status": run.get("status"),
            "conclusion": run.get("conclusion"),
            "created_at": run.get("created_at"),
            "url": run.get("html_url"),
        },
        "required_jobs": evidence_jobs,
        "binary_artifacts_reused": False,
        "scope_note": (
            "This evidence records successful free-CI validation. The CI workflow "
            "does not upload reusable kernel, boot-chain, firmware, or image binaries."
        ),
        "not_required": [
            "gfx906 compile checks: the headless image intentionally contains no ROCm userspace payload"
        ],
    }

    args.output.parent.mkdir(parents=True, exist_ok=True)
    if args.output.exists() or args.output.is_symlink():
        raise SystemExit(f"refusing to overwrite existing CI evidence file: {args.output}")
    temporary = args.output.with_name(args.output.name + ".tmp")
    temporary.write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    temporary.replace(args.output)
    print(
        "PASS: exact-commit standard CI evidence verified "
        f"(run {run_id}, {len(evidence_jobs)} required jobs)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
