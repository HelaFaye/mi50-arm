#!/usr/bin/env python3
"""Print the persistent root of the containerd daemon serving Docker."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT_RE = re.compile(r'^\s*root\s*=\s*["\']([^"\']+)["\']\s*(?:#.*)?$')
DEFAULT_SOCKET = "/run/containerd/containerd.sock"


def read_argv(path: Path) -> list[str] | None:
    try:
        return [item.decode(errors="replace") for item in path.read_bytes().split(b"\0") if item]
    except OSError:
        return None


def option(argv: list[str], names: tuple[str, ...]) -> str | None:
    for index, arg in enumerate(argv):
        for name in names:
            if arg == name and index + 1 < len(argv):
                return argv[index + 1]
            if arg.startswith(name + "="):
                return arg.split("=", 1)[1]
    return None


def canonical(value: str) -> str:
    return str(Path(value).expanduser().resolve(strict=False))


def config_root(binary: str, config: str | None) -> str:
    command = [binary]
    if config:
        command.extend(["--config", config])
    command.extend(["config", "dump"])
    result = subprocess.run(
        command, check=False, text=True, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=15,
    )
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"containerd config dump exited {result.returncode}")
    for line in result.stdout.splitlines():
        match = ROOT_RE.match(line)
        if match:
            return canonical(match.group(1))
    raise RuntimeError("effective containerd configuration did not report a top-level root")


def process_rows(proc_root: Path) -> list[tuple[int, list[str]]]:
    rows = []
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        argv = read_argv(entry / "cmdline")
        if argv:
            rows.append((int(entry.name), argv))
    return rows


def inspect(proc_root: Path, containerd_bin: str) -> tuple[int, str]:
    rows = process_rows(proc_root)
    dockerd = [(pid, argv) for pid, argv in rows if Path(argv[0]).name == "dockerd"]
    containerd = [(pid, argv) for pid, argv in rows if Path(argv[0]).name == "containerd"]
    if not containerd:
        raise RuntimeError("no running containerd process was found")

    docker_sockets = {
        option(argv, ("--containerd", "--containerd-address")) or DEFAULT_SOCKET
        for _, argv in dockerd
    }
    if not docker_sockets:
        # If dockerd's command line is hidden, accept only one daemon.
        if len(containerd) != 1:
            raise RuntimeError("dockerd socket is unavailable and containerd daemon selection is ambiguous")
        matches = containerd
    else:
        matches = []
        for pid, argv in containerd:
            address = option(argv, ("--address",)) or DEFAULT_SOCKET
            if address in docker_sockets:
                matches.append((pid, argv))
        if not matches:
            raise RuntimeError("no containerd process matched dockerd's configured socket")
        if len(matches) > 1:
            raise RuntimeError("multiple containerd daemons matched dockerd; refusing to guess")

    pid, argv = matches[0]
    root_arg = option(argv, ("--root",))
    root = canonical(root_arg) if root_arg else config_root(
        containerd_bin, option(argv, ("--config", "-c"))
    )
    return pid, root


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--proc-root", type=Path, default=Path("/proc"))
    parser.add_argument("--containerd-bin", default="containerd")
    args = parser.parse_args()
    try:
        pid, root = inspect(args.proc_root, args.containerd_bin)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"inspect-containerd-root: {error}", file=sys.stderr)
        return 1
    print(f"{pid}\t{root}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
