#!/usr/bin/env python3
"""Guard the host RADV feature against accidental loss during WIP catch-up merges."""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = {
    "helper": ROOT / "scripts/test-host-radv.sh",
    "mock suite": ROOT / "tests/test-host-radv.sh",
    "plan": ROOT / "docs/HARDWARE-TESTS.md",
    "readme": ROOT / "README.md",
    "testing log": ROOT / "TESTING.md",
    "agent rules": ROOT / "AGENTS.md",
    "CI": ROOT / ".github/workflows/ci.yml",
}

missing = [name for name, path in FILES.items() if not path.is_file()]
if missing:
    raise SystemExit("FAIL: host RADV integration files missing: " + ", ".join(missing))

helper = FILES["helper"].read_text(encoding="utf-8")
suite = FILES["mock suite"].read_text(encoding="utf-8")
plan = FILES["plan"].read_text(encoding="utf-8")
readme = FILES["readme"].read_text(encoding="utf-8")
testing = FILES["testing log"].read_text(encoding="utf-8")
agents = FILES["agent rules"].read_text(encoding="utf-8")
ci = FILES["CI"].read_text(encoding="utf-8")

checks = {
    "helper supports inventory/build/parity/QEMU probe": all(
        flag in helper for flag in ("--build", "--parity", "--qemu-probe")
    ),
    "parity pins and records the selected Vulkan device": all(
        token in helper
        for token in ("GGML_VK_VISIBLE_DEVICES", "selected_vulkan_gpu_index", "Vulkan0")
    ),
    "helper keeps display hardware host-owned": all(
        token in helper for token in ("Do not run as root", "Wayland session detected", "does not change KWin")
    ),
    "mock suite covers Wayland, device selection, parity, and QEMU": all(
        token in suite for token in ("Wayland session recorded", "ambiguous integrated", "selected-device parity", "QEMU VirtIO probe")
    ),
    "hardware plan documents all three helper entry points": all(
        command in plan
        for command in (
            "./scripts/test-host-radv.sh",
            "./scripts/test-host-radv.sh --build --parity",
            "./scripts/test-host-radv.sh --qemu-probe",
        )
    ),
    "hardware plan preserves MI50 qualification boundary": all(
        token in plan for token in ("gfx906", "ROCm/KFD", "PCIe BAR", "MI50 hardware")
    ),
    "CI runs ShellCheck and the mocked host RADV suite": (
        "shellcheck -x scripts/*.sh tests/test-tune-rk3588-pcie.sh tests/test-host-radv.sh" in ci
        and "bash tests/test-host-radv.sh" in ci
        and "python3 tests/test-host-radv-contract.py" in ci
    ),
    "README and project rules expose the host RADV evidence category": (
        "scripts/test-host-radv.sh" in readme
        and "host RADV validation" in testing
        and "host RADV validation" in agents
    ),
}

failed = [name for name, passed in checks.items() if not passed]
for name, passed in checks.items():
    print(("PASS" if passed else "FAIL") + ": " + name)
print(f"{len(checks) - len(failed)}/{len(checks)} host RADV integration contracts passed")
if failed:
    raise SystemExit(1)
