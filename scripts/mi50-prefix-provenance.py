#!/usr/bin/env python3
"""Versioned, path-safe provenance checks for the cached MI50 ROCm prefix."""
from __future__ import annotations
import argparse
import hashlib
import re
import sys
from pathlib import Path, PurePosixPath

BUILD_SCRIPT = "scripts/build-rocm-arm64-cross.sh"
PATCH_REFERENCE = re.compile(r"patches/[A-Za-z0-9_.-]+\.patch")
LEGACY_MI50_REPO_SHA = "bb2bcf53f050b7adf52b3c5dbab5717b949ca95b"
LEGACY_LABEL_SUFFIX = "/Carbide/platform/mi50-arm"
# Armbian framework refs that earlier pins recorded in prefix manifests. The
# ROCm cross-build (build-rocm-arm64-cross.sh) uses its own Ubuntu Noble
# sysroot and reads nothing from the Armbian framework; the ref is a provenance
# label. A prefix labelled with one of these exact refs stays reusable after a
# framework pin update when its full input digest still matches; the verifier
# reports the recorded ref so the image manifest keeps it.
PRIOR_ARMBIAN_REFS = frozenset({
    "db15c9ea657a9723dfb62d0c862d17a33987d12a",  # framework before mi50-arm PR #26
})
HEX_40 = re.compile(r"^[0-9a-f]{40}$")
HEX_64 = re.compile(r"^[0-9a-f]{64}$")


def input_paths(source_root: Path) -> list[str]:
    root = source_root.resolve(strict=True)
    script = root / BUILD_SCRIPT
    if not script.is_file():
        raise ValueError(f"missing ROCm build script: {script}")
    patches = sorted(set(PATCH_REFERENCE.findall(script.read_text(encoding="utf-8"))))
    paths = [BUILD_SCRIPT, *patches]
    for relative in paths:
        rel = PurePosixPath(relative)
        if rel.is_absolute() or ".." in rel.parts:
            raise ValueError(f"unsafe ROCm input path: {relative}")
        path = root.joinpath(*rel.parts)
        try:
            resolved = path.resolve(strict=True)
        except OSError as exc:
            raise ValueError(f"missing ROCm build input {relative}: {exc}") from exc
        if not resolved.is_relative_to(root) or not resolved.is_file():
            raise ValueError(f"ROCm input escapes source root or is not a file: {relative}")
    return paths


def _input_digest(source_root: Path, label_root: str | None) -> str:
    root = source_root.resolve(strict=True)
    records = []
    for relative in input_paths(root):
        content_sha = hashlib.sha256((root / relative).read_bytes()).hexdigest()
        label = relative if label_root is None else f"{label_root}/{relative}"
        records.append(f"{content_sha}  {label}\n")
    return hashlib.sha256("".join(records).encode("utf-8")).hexdigest()


def prefix_inputs_sha_v2(source_root: Path) -> str:
    """Path-independent digest for newly built prefixes."""
    return _input_digest(source_root, None)


def prefix_inputs_sha_v1(source_root: Path, legacy_source_label: str) -> str:
    """Recreate the historical sha256sum aggregate with its old absolute labels."""
    label = legacy_source_label.rstrip("/")
    if not label.startswith("/") or any(ch.isspace() for ch in label):
        raise ValueError("legacy source label must be an absolute path without whitespace")
    if not label.endswith(LEGACY_LABEL_SUFFIX):
        raise ValueError(f"legacy source label must end in {LEGACY_LABEL_SUFFIX!r}")
    if any(part in (".", "..") for part in PurePosixPath(label).parts):
        raise ValueError("legacy source label must not contain dot path components")
    return _input_digest(source_root, label)


def parse_manifest(content: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line_number, line in enumerate(content.splitlines(), start=1):
        if not line:
            continue
        if "=" not in line:
            raise ValueError(f"malformed manifest line {line_number}")
        key, value = line.split("=", 1)
        if not re.fullmatch(r"[A-Z0-9_]+", key):
            raise ValueError(f"invalid manifest key on line {line_number}: {key!r}")
        if key in values:
            raise ValueError(f"duplicate manifest key: {key}")
        values[key] = value
    return values


def verify_manifest(content: str, source_root: Path, *,
                    expected_rocm_version: str, expected_armbian_ref: str,
                    legacy_source_label: str | None = None) -> dict[str, str]:
    values = parse_manifest(content)
    required = ("ROCM_VER", "PREFIX_INPUTS_SHA", "MI50_REPO_SHA", "ARMBIAN_REF")
    missing = [key for key in required if not values.get(key)]
    if missing:
        raise ValueError(f"prefix manifest is missing required fields: {', '.join(missing)}")
    if values["ROCM_VER"] != expected_rocm_version:
        raise ValueError(f"ROCm version mismatch: expected {expected_rocm_version}, found {values['ROCM_VER']}")
    if values["ARMBIAN_REF"] != expected_armbian_ref and values["ARMBIAN_REF"] not in PRIOR_ARMBIAN_REFS:
        raise ValueError(f"Armbian ref mismatch: expected {expected_armbian_ref}, found {values['ARMBIAN_REF']}")
    source_sha, digest = values["MI50_REPO_SHA"], values["PREFIX_INPUTS_SHA"]
    if not HEX_40.fullmatch(source_sha):
        raise ValueError("manifest MI50_REPO_SHA is not a lowercase 40-character commit")
    if not HEX_64.fullmatch(digest):
        raise ValueError("manifest PREFIX_INPUTS_SHA is not a lowercase SHA-256")

    version = values.get("PREFIX_INPUTS_SHA_VERSION")
    if version == "2":
        actual, verified_version = prefix_inputs_sha_v2(source_root), "v2"
    elif version is None:
        if source_sha != LEGACY_MI50_REPO_SHA:
            raise ValueError(f"unversioned legacy prefix is accepted only from original MI50 source {LEGACY_MI50_REPO_SHA}")
        if not legacy_source_label:
            raise ValueError("legacy prefix requires the validated Carbide historical source-path label")
        actual = prefix_inputs_sha_v1(source_root, legacy_source_label)
        verified_version = "legacy-v1"
    else:
        raise ValueError(f"unsupported PREFIX_INPUTS_SHA_VERSION: {version!r}")

    if actual != digest:
        raise ValueError(f"prefix input digest mismatch for {verified_version}: manifest={digest}, current={actual}")
    return {"version": verified_version, "source_sha": source_sha, "digest": actual,
            "armbian_ref": values["ARMBIAN_REF"]}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    digest_parser = commands.add_parser("digest")
    digest_parser.add_argument("--source-root", required=True, type=Path)
    digest_parser.add_argument("--version", choices=("2",), default="2")
    verify_parser = commands.add_parser("verify")
    verify_parser.add_argument("--manifest", required=True, type=Path)
    verify_parser.add_argument("--source-root", required=True, type=Path)
    verify_parser.add_argument("--rocm-version", required=True)
    verify_parser.add_argument("--armbian-ref", required=True)
    verify_parser.add_argument("--legacy-source-label")
    args = parser.parse_args()
    try:
        if args.command == "digest":
            print(prefix_inputs_sha_v2(args.source_root))
            return 0
        result = verify_manifest(
            args.manifest.read_text(encoding="utf-8"), args.source_root,
            expected_rocm_version=args.rocm_version,
            expected_armbian_ref=args.armbian_ref,
            legacy_source_label=args.legacy_source_label,
        )
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"{result['version']}|{result['source_sha']}|{result['digest']}|{result['armbian_ref']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
