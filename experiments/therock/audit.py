#!/usr/bin/env python3
"""Audit the pinned TheRock source for the MI50 ARM64 experiment.

This checks upstream metadata and build topology only. It does not build ROCm,
prove cross-compilation, or establish runtime support on a physical MI50.
"""

from __future__ import annotations

import argparse
import ast
import json
import re
import subprocess
import sys
import tomllib
from pathlib import Path


LOCK_PATH = Path(__file__).with_name("lock.json")


def fail(message: str, errors: list[str]) -> None:
    errors.append(message)


def git_head(source: Path) -> str:
    return subprocess.check_output(
        ["git", "-C", str(source), "rev-parse", "HEAD"],
        text=True,
        stderr=subprocess.STDOUT,
    ).strip()


def load_text(source: Path, relative: str, errors: list[str]) -> str:
    path = source / relative
    if not path.is_file():
        fail(f"Missing upstream file: {relative}", errors)
        return ""
    return path.read_text(encoding="utf-8")


def markdown_report(
    lock: dict,
    version: str,
    commit: str,
    exclusions: list[str],
    gpu_rows: list[list[str]],
    matrix: dict,
    artifacts: dict,
    errors: list[str],
) -> str:
    rows = [
        "# TheRock ARM64 / gfx906 source audit",
        "",
        f"- Upstream version: {version}",
        f"- Pinned commit: `{commit}`",
        f"- GPU target: `{lock['gpu_target']}`",
        "- Audit scope: source metadata and build topology only",
        "",
        "## gfx906 exclusions",
        "",
    ]
    rows.extend(f"- `{item}`" for item in exclusions)
    rows.extend(
        [
            "",
            "## GPU readiness table",
            "",
            "| Architecture | Target | Build passing | Sanity tested | Release ready |",
            "|---|---|---:|---:|---:|",
        ]
    )
    for gpu_row in gpu_rows:
        rows.append("| " + " | ".join(gpu_row[:5]) + " |")
    rows.extend(
        [
            "",
            "## CI coverage",
            "",
            f"- Build triggers: `{matrix['builds_on_trigger']}`",
            f"- Test triggers: `{matrix['tests_on_trigger']}`",
            f"- Sanity-check-only family: `{matrix['sanity_check_only_for_family']}`",
            f"- Linux test runner: `{matrix['test_runs_on'] or '(none)'}`",
            "",
            "## Minimal core artifact chain",
            "",
        ]
    )
    for name, artifact in artifacts.items():
        deps = ", ".join(f"`{dep}`" for dep in artifact["artifact_deps"])
        rows.append(f"- `{name}` ({artifact['type']}): {deps}")
    rows.extend(
        [
            "",
            "## Interpretation",
            "",
            "The pinned source declares gfx906 and ARM64 host-processor handling. "
            "It does not establish an upstream-validated x86_64-to-AArch64 "
            "cross-build or MI50 runtime validation. A native ARM64 build and "
            "physical MI50 tests remain required.",
            "",
            "## Audit errors",
            "",
        ]
    )
    if errors:
        rows.extend(f"- {error}" for error in errors)
    else:
        rows.append("- None")
    return "\n".join(rows) + "\n"


def audit(source: Path) -> tuple[str, list[str]]:
    errors: list[str] = []
    lock = json.loads(LOCK_PATH.read_text(encoding="utf-8"))

    try:
        commit = git_head(source)
    except subprocess.CalledProcessError as exc:
        raise SystemExit(
            f"Cannot determine TheRock checkout revision:\n{exc.output}"
        ) from exc

    if commit != lock["commit"]:
        fail(
            f"TheRock checkout is {commit}; expected pinned commit {lock['commit']}",
            errors,
        )

    version_data = json.loads(load_text(source, "version.json", errors) or "{}")
    version = str(version_data.get("rocm-version", ""))
    if version != lock["version"]:
        fail(f"TheRock version is {version!r}; expected {lock['version']!r}", errors)

    target_cmake = load_text(source, "cmake/therock_amdgpu_targets.cmake", errors)
    target_match = re.search(
        r"therock_add_amdgpu_target\(gfx906\b(?P<body>.*?)^\)",
        target_cmake,
        re.MULTILINE | re.DOTALL,
    )
    exclusions: list[str] = []
    if not target_match:
        fail("Could not locate the gfx906 target declaration", errors)
    else:
        body = target_match.group("body")
        if "Radeon VII / MI50" not in body:
            fail("gfx906 target no longer identifies MI50/Radeon VII", errors)
        exclude_match = re.search(
            r"EXCLUDE_TARGET_PROJECTS(?P<items>.*)",
            body,
            re.DOTALL,
        )
        if exclude_match:
            exclusions = re.findall(
                r"^\s+([A-Za-z0-9_-]+)\s*(?:#.*)?$",
                exclude_match.group("items"),
                re.MULTILINE,
            )
        expected_exclusions = {
            "hipBLASLt",
            "hipSPARSELt",
            "composable_kernel",
            "rocWMMA",
            "hipTensor",
            "rocprofiler-compute",
        }
        if set(exclusions) != expected_exclusions:
            fail(
                "gfx906 exclusion set changed: "
                f"expected {sorted(expected_exclusions)}, got {sorted(exclusions)}",
                errors,
            )

    supported = load_text(source, "SUPPORTED_GPUS.md", errors)
    gpu_rows: list[list[str]] = []
    linux_support = supported.split("## ROCm on Windows", 1)[0]
    for line in linux_support.splitlines():
        if re.search(r"\|\s*gfx906\s*\|", line):
            cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if len(cells) >= 5:
                gpu_rows.append(cells[:5])
    if len(gpu_rows) != 2:
        fail(f"Expected two gfx906 Linux readiness rows; found {len(gpu_rows)}", errors)
    for cells in gpu_rows:
        if "✅" not in cells[2]:
            fail(f"gfx906 build-passing mark missing from row: {cells}", errors)
        if "✅" in cells[3] or "✅" in cells[4]:
            fail(f"gfx906 unexpectedly marked sanity-tested/release-ready: {cells}", errors)

    matrix_text = load_text(
        source, "build_tools/github_actions/amdgpu_family_matrix.py", errors
    )
    matrix_match = re.search(
        r'^    "gfx906": \{\s*\n(?P<body>.*?)(?=^    "gfx[0-9a-z]+": \{|\Z)',
        matrix_text,
        re.MULTILINE | re.DOTALL,
    )
    matrix = {
        "builds_on_trigger": [],
        "tests_on_trigger": [],
        "sanity_check_only_for_family": False,
        "test_runs_on": "",
    }
    if not matrix_match:
        fail("Could not locate gfx906 in the upstream CI family matrix", errors)
    else:
        block = matrix_match.group("body").split('"windows":', 1)[0]
        for key in ("builds_on_trigger", "tests_on_trigger"):
            match = re.search(rf'"{key}":\s*(\[[^]]*\])', block)
            if match:
                matrix[key] = ast.literal_eval(match.group(1))
        sanity = re.search(r'"sanity_check_only_for_family":\s*(True|False)', block)
        if sanity:
            matrix["sanity_check_only_for_family"] = sanity.group(1) == "True"
        runner = re.search(r'"test-runs-on":\s*"([^"]*)"', block)
        if runner:
            matrix["test_runs_on"] = runner.group(1)

        if matrix["builds_on_trigger"] != ["nightly"]:
            fail(
                "gfx906 build trigger policy changed: "
                f"{matrix['builds_on_trigger']!r}",
                errors,
            )
        if matrix["tests_on_trigger"] != []:
            fail(
                "gfx906 test trigger policy changed: "
                f"{matrix['tests_on_trigger']!r}",
                errors,
            )
        if not matrix["sanity_check_only_for_family"]:
            fail("gfx906 sanity-check-only CI marker changed", errors)
        if matrix["test_runs_on"]:
            fail(f"gfx906 unexpectedly has a test runner: {matrix['test_runs_on']}", errors)

    topology_text = load_text(source, "BUILD_TOPOLOGY.toml", errors)
    try:
        topology = tomllib.loads(topology_text)
    except tomllib.TOMLDecodeError as exc:
        fail(f"Cannot parse upstream BUILD_TOPOLOGY.toml: {exc}", errors)
        topology = {}

    all_artifacts = topology.get("artifacts", {})
    expected_artifacts = {
        "amd-llvm": {"sysdeps"},
        "core-runtime": {"base", "sysdeps", "amd-llvm"},
        "core-kpack": {"sysdeps"},
        "core-hip": {"core-runtime", "amd-llvm", "core-kpack"},
    }
    selected_artifacts: dict[str, dict] = {}
    for name, dependencies in expected_artifacts.items():
        artifact = all_artifacts.get(name)
        if artifact is None:
            fail(f"Required core artifact is missing: {name}", errors)
            continue
        deps = set(artifact.get("artifact_deps", []))
        if not dependencies.issubset(deps):
            fail(
                f"{name} dependency chain changed: expected at least "
                f"{sorted(dependencies)}, got {sorted(deps)}",
                errors,
            )
        if artifact.get("type") != "target-neutral":
            fail(f"{name} is no longer target-neutral", errors)
        if "aarch64" in artifact.get("disable_processors", []):
            fail(f"{name} is disabled on AArch64", errors)
        selected_artifacts[name] = {
            "type": artifact.get("type", ""),
            "artifact_deps": artifact.get("artifact_deps", []),
        }

    runtime_paths = set(all_artifacts.get("core-runtime", {}).get("source_paths", []))
    if "rocminfo" not in runtime_paths:
        fail("core-runtime no longer includes rocminfo in source_paths", errors)

    feature_cmake = load_text(source, "cmake/therock_features.cmake", errors)
    if 'elseif(_proc_lower MATCHES "^(aarch64|arm64' not in feature_cmake:
        fail("TheRock CMake feature logic no longer normalizes AArch64", errors)

    report = markdown_report(
        lock, version, commit, exclusions, gpu_rows, matrix, selected_artifacts, errors
    )
    return report, errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path, help="TheRock git checkout")
    parser.add_argument("--summary", type=Path, help="Append report to a GitHub step summary")
    args = parser.parse_args()

    report, errors = audit(args.source.resolve())
    print(report, end="")
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as stream:
            stream.write(report)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
