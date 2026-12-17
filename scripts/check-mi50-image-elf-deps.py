#!/usr/bin/env python3
"""Check that ROCm ELF dependencies exist inside a mounted target rootfs.

This is a dependency-presence audit, not a dynamic-loader execution test. It
checks every ELF below /opt/rocm and recursively resolves DT_NEEDED entries
against the target rootfs, including $ORIGIN paths and in-root symlinks.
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


def check_closure(rootfs: Path, rocm: Path) -> tuple[int, int]:
    default_dirs = library_directories(rootfs)
    queue = deque(
        (path, logical_path(rootfs, path)) for path in elf_files_under(rocm)
    )
    if not queue:
        raise RuntimeError(f"No ELF objects found under {logical_path(rootfs, rocm)}")

    seen: set[str] = set()
    checked_objects = 0
    checked_dependencies = 0
    failures: list[str] = []

    while queue:
        obj, obj_logical = queue.popleft()
        identity = str(obj)
        if identity in seen:
            continue
        seen.add(identity)
        checked_objects += 1

        needed, raw_rpaths = read_dynamic(obj)
        search_dirs = expand_rpaths(obj_logical, raw_rpaths) + default_dirs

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

            checked_dependencies += 1
            queue.append((resolved, logical_path(rootfs, resolved)))

    if failures:
        raise RuntimeError("\n".join(failures[:100]))
    return checked_objects, checked_dependencies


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
        objects, dependencies = check_closure(rootfs, rocm)
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1

    print(
        "PASS: Resolute DT_NEEDED closure resolved for "
        f"{objects} ELF object(s) and {dependencies} dependency edge(s)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
