#!/usr/bin/env python3
"""Check ROCm dependency closure and GNU symbol versions in a mounted target rootfs.

The audit resolves every DT_NEEDED entry and checks each ELF's GNU version
requirements against the definitions exported by the exact resolved library
inside the target rootfs. It is not a dynamic-loader execution test.
"""
from __future__ import annotations

import argparse
from collections import deque
import os
import posixpath
import re
import stat
import subprocess
import sys
from pathlib import Path, PurePosixPath


def resolve_in_root(rootfs: Path, container_path: str) -> Path | None:
    """Resolve a container-absolute path without following links on the host."""
    if not container_path.startswith("/"):
        container_path = "/" + container_path
    parts = deque(PurePosixPath(posixpath.normpath(container_path)).parts[1:])
    resolved: list[str] = []
    links = 0

    while parts:
        part = parts.popleft()
        if part in ("", "."):
            continue
        if part == "..":
            if not resolved:
                return None
            resolved.pop()
            continue

        candidate = rootfs.joinpath(*resolved, part)
        try:
            mode = candidate.lstat().st_mode
        except OSError:
            return None

        if stat.S_ISLNK(mode):
            links += 1
            if links > 40:
                return None
            target = PurePosixPath(os.readlink(candidate))
            if target.is_absolute():
                resolved.clear()
                target_parts = target.parts[1:]
            else:
                target_parts = target.parts
            parts = deque((*target_parts, *parts))
            continue

        resolved.append(part)
        if parts and not stat.S_ISDIR(mode):
            return None

    result = rootfs.joinpath(*resolved)
    return result if result.exists() else None


def logical_path(rootfs: Path, path: Path) -> str:
    return "/" + path.relative_to(rootfs).as_posix()


def library_directories(rootfs: Path) -> list[str]:
    directories = [
        "/opt/rocm/lib",
        "/opt/rocm/lib64",
        "/opt/rocm/llvm/lib",
        "/opt/rocm/lib/llvm/lib",
        "/lib",
        "/lib64",
        "/usr/lib",
        "/usr/lib64",
        "/usr/local/lib",
    ]
    for parent in ("/lib", "/usr/lib"):
        resolved = resolve_in_root(rootfs, parent)
        if resolved is None or not resolved.is_dir():
            continue
        try:
            children = sorted(resolved.iterdir())
        except OSError:
            continue
        for child in children:
            if child.is_dir() and (
                "-linux-gnu" in child.name or child.name.startswith("aarch64")
            ):
                directories.append(posixpath.join(parent, child.name))
    return list(dict.fromkeys(directories))


def read_dynamic(path: Path) -> tuple[list[str], list[str]]:
    result = subprocess.run(
        ["readelf", "-d", str(path)],
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if result.returncode:
        if "no dynamic section" in result.stdout.lower():
            return [], []
        raise RuntimeError(f"readelf failed for {path}: {result.stdout.strip()}")

    needed: list[str] = []
    rpaths: list[str] = []
    for line in result.stdout.splitlines():
        match = re.search(r"\(NEEDED\).*Shared library: \[([^]]+)\]", line)
        if match:
            needed.append(match.group(1))
        if "(RPATH)" in line or "(RUNPATH)" in line:
            match = re.search(r"\[([^]]*)\]", line)
            if match:
                rpaths.extend(entry for entry in match.group(1).split(":") if entry)
    return needed, rpaths


def read_version_metadata(path: Path) -> tuple[dict[str, set[str]], set[str]]:
    """Return version requirements by dependency SONAME and exported version names."""
    result = subprocess.run(
        ["readelf", "-V", str(path)],
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env={**os.environ, "LC_ALL": "C"},
    )
    if result.returncode:
        raise RuntimeError(f"readelf version-info failed for {path}: {result.stdout.strip()}")

    requirements: dict[str, set[str]] = {}
    definitions: set[str] = set()
    section = None
    current_file = None
    for line in result.stdout.splitlines():
        if "Version needs section" in line:
            section = "needs"
            current_file = None
            continue
        if "Version definition section" in line:
            section = "definitions"
            current_file = None
            continue

        if section == "needs":
            file_match = re.search(r"\bFile:\s*(\S+)", line)
            if file_match:
                current_file = file_match.group(1)
            name_match = re.search(r"\bName:\s*(\S+)", line)
            if current_file and name_match and not re.search(r"\bFlags:\s*WEAK\b", line):
                requirements.setdefault(current_file, set()).add(name_match.group(1))
        elif section == "definitions":
            # The BASE entry names the library itself, not an exported ABI version.
            if re.search(r"\bFlags:\s*BASE\b", line):
                continue
            name_match = re.search(r"\bName:\s*(\S+)", line)
            if name_match:
                definitions.add(name_match.group(1))

    return requirements, definitions


def expand_rpaths(logical_object: str, entries: list[str]) -> list[str]:
    origin = posixpath.dirname(logical_object)
    result: list[str] = []
    for entry in entries:
        expanded = entry.replace("${ORIGIN}", origin).replace("$ORIGIN", origin)
        if not expanded.startswith("/"):
            expanded = posixpath.join(origin, expanded)
        result.append(posixpath.normpath(expanded))
    return result


def elf_files_under(root: Path):
    for directory, dirs, files in os.walk(root, followlinks=False):
        base = Path(directory)
        dirs[:] = [name for name in dirs if not (base / name).is_symlink()]
        for name in files:
            path = base / name
            if path.is_symlink():
                continue
            try:
                with path.open("rb") as stream:
                    if stream.read(4) == b"\x7fELF":
                        yield path
            except OSError:
                continue


def check_closure(rootfs: Path, rocm: Path) -> tuple[int, int, int]:
    default_dirs = library_directories(rootfs)
    queue = deque(
        (path, logical_path(rootfs, path)) for path in elf_files_under(rocm)
    )
    if not queue:
        raise RuntimeError(f"No ELF objects found under {logical_path(rootfs, rocm)}")

    seen: set[str] = set()
    version_cache: dict[str, tuple[dict[str, set[str]], set[str]]] = {}
    checked_objects = 0
    checked_dependencies = 0
    checked_version_requirements = 0
    failures: list[str] = []

    def versions(path: Path) -> tuple[dict[str, set[str]], set[str]]:
        key = str(path)
        if key not in version_cache:
            version_cache[key] = read_version_metadata(path)
        return version_cache[key]

    while queue:
        obj, obj_logical = queue.popleft()
        identity = str(obj)
        if identity in seen:
            continue
        seen.add(identity)
        checked_objects += 1

        needed, raw_rpaths = read_dynamic(obj)
        version_requirements, _ = versions(obj)
        search_dirs = expand_rpaths(obj_logical, raw_rpaths) + default_dirs
        resolved_by_soname: dict[str, Path] = {}

        for soname in needed:
            candidates = (
                [soname]
                if soname.startswith("/")
                else [posixpath.join(directory, soname) for directory in search_dirs]
            )
            resolved = None
            for candidate in candidates:
                resolved = resolve_in_root(rootfs, candidate)
                if resolved is not None and resolved.is_file():
                    break
                resolved = None

            if resolved is None:
                failures.append(
                    f"{obj_logical}: DT_NEEDED {soname} not found in the target rootfs"
                )
                continue

            resolved_by_soname[soname] = resolved
            checked_dependencies += 1
            queue.append((resolved, logical_path(rootfs, resolved)))

        for soname, required_versions in version_requirements.items():
            dependency = resolved_by_soname.get(soname)
            if dependency is None:
                failures.append(
                    f"{obj_logical}: GNU version requirements reference {soname}, "
                    "but that library was not resolved from DT_NEEDED"
                )
                continue
            _, exported_versions = versions(dependency)
            missing = required_versions - exported_versions
            if missing:
                failures.append(
                    f"{obj_logical}: {soname} in the target rootfs does not export "
                    "required GNU version(s): " + ", ".join(sorted(missing))
                )
            else:
                checked_version_requirements += len(required_versions)

    if failures:
        raise RuntimeError("\n".join(failures[:100]))
    return checked_objects, checked_dependencies, checked_version_requirements


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rocm_prefix", type=Path, help="mounted /opt/rocm directory")
    parser.add_argument("rootfs", type=Path, help="mountpoint of the target root filesystem")
    args = parser.parse_args()

    rootfs = args.rootfs.resolve()
    rocm = args.rocm_prefix.resolve()
    if not rootfs.is_dir():
        parser.error(f"rootfs is not a directory: {rootfs}")
    if not rocm.is_dir():
        parser.error(f"ROCm prefix is not a directory: {rocm}")
    try:
        rocm.relative_to(rootfs)
    except ValueError:
        parser.error("ROCm prefix must be inside the target rootfs")

    try:
        objects, dependencies, version_requirements = check_closure(rootfs, rocm)
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1

    print(
        "PASS: Resolute DT_NEEDED closure and GNU symbol-version requirements resolved for "
        f"{objects} ELF object(s), {dependencies} dependency edge(s), and "
        f"{version_requirements} version requirement(s)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
