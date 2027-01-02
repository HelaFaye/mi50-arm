#!/usr/bin/env python3
"""Regression tests for dockerd-selected containerd root inspection."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "mi50_containerd_root", ROOT / "scripts/inspect-containerd-root.py"
)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def row(proc: Path, pid: int, *argv: str) -> None:
    directory = proc / str(pid)
    directory.mkdir(parents=True)
    (directory / "cmdline").write_bytes(b"\0".join(arg.encode() for arg in argv) + b"\0")


def run() -> None:
    with tempfile.TemporaryDirectory(prefix="mi50-containerd-inspect-") as temp:
        root = Path(temp)
        proc = root / "proc"
        proc.mkdir()
        row(proc, 100, "/usr/bin/dockerd", "-H", "fd://",
            "--containerd=/run/containerd/armbian.sock")
        row(proc, 200, "/usr/bin/containerd", "--address",
            "/run/containerd/normal.sock", "--root", str(root / "normal"))
        row(proc, 201, "/usr/bin/containerd", "--address",
            "/run/containerd/armbian.sock", "--root", str(root / "armbian"))
        pid, active = MODULE.inspect(proc, "/unused/containerd")
        assert pid == 201
        assert active == str(root / "armbian")

        # Ambiguous daemon selection must fail closed.
        ambiguous = root / "proc-ambiguous"
        ambiguous.mkdir()
        row(ambiguous, 301, "/usr/bin/containerd", "--root", str(root / "one"))
        row(ambiguous, 302, "/usr/bin/containerd", "--root", str(root / "two"))
        try:
            MODULE.inspect(ambiguous, "/unused/containerd")
        except RuntimeError as error:
            assert "multiple containerd" in str(error)
        else:
            raise AssertionError("ambiguous containerd daemons were accepted")

        # A daemon without --root must be resolved from its effective config.
        configured = root / "proc-config"
        configured.mkdir()
        row(configured, 400, "/usr/bin/dockerd", "--containerd",
            "/run/containerd/containerd.sock")
        config = root / "containerd.toml"
        config.write_text('version = 2\nroot = "' + str(root / "configured") + '"\n')
        fake_bin = root / "containerd"
        fake_bin.write_text(
            "#!/bin/sh\nprintf 'version = 2\\nroot = \"" +
            str(root / "configured") + "\"\\n'\n"
        )
        fake_bin.chmod(0o755)
        row(configured, 401, "/usr/bin/containerd", "--config", str(config))
        pid, active = MODULE.inspect(configured, str(fake_bin))
        assert pid == 401
        assert active == str(root / "configured")


if __name__ == "__main__":
    run()
    print("PASS: dockerd-selected containerd root is resolved and ambiguity fails closed.")
