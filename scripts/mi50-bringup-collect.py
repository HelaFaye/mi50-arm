#!/usr/bin/env python3
"""Collect read-only RK3588 / MI50 bring-up evidence for one boot.

The existing check-mi50.sh remains authoritative for PCIe, BAR, VBIOS,
coherency, AMDGPU, KFD and ROCm checks. This program captures its complete
output plus the surrounding kernel, firmware, device-tree and userspace state.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import gzip
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import time
from typing import Any

SCHEMA = "mi50-bringup-results-v1"
STATUS_RE = re.compile(r"^\s*\[(PASS|WARN|FAIL)\]\s*(.*?)\s*$")
GPU_IDS = {"0x66a0", "0x66a1", "0x66a2", "0x66a3", "0x66a7", "0x66af"}
SENSITIVE_WARNING = (
    "Reports may contain PCI identifiers, serial numbers, network details and kernel logs. "
    "Review and redact them before sharing."
)


def read_text(path: Path, limit: int = 512 * 1024) -> str:
    try:
        return path.read_bytes()[:limit].replace(b"\0", b" ").decode("utf-8", errors="replace").strip()
    except OSError:
        return ""


def command(args: list[str], timeout: int = 30,
            env_overrides: dict[str, str] | None = None) -> dict[str, Any]:
    env = os.environ.copy()
    env.pop("HSA_OVERRIDE_GFX_VERSION", None)
    env["HSA_USERPTR_FOR_PAGED_MEM"] = "0"
    if env_overrides:
        env.update(env_overrides)
    try:
        result = subprocess.run(
            args, text=True, errors="replace", capture_output=True,
            timeout=timeout, check=False, env=env,
        )
        return {
            "available": True,
            "returncode": result.returncode,
            "stdout": result.stdout,
            "stderr": result.stderr,
        }
    except FileNotFoundError:
        return {"available": False, "returncode": 127, "stdout": "", "stderr": f"{args[0]} not installed"}
    except subprocess.TimeoutExpired as exc:
        stdout = exc.stdout or ""
        stderr = exc.stderr or ""
        if isinstance(stdout, bytes):
            stdout = stdout.decode("utf-8", errors="replace")
        if isinstance(stderr, bytes):
            stderr = stderr.decode("utf-8", errors="replace")
        return {
            "available": True, "returncode": 124, "stdout": stdout,
            "stderr": f"Timed out after {timeout}s\n{stderr}",
        }


def pci_inventory(root: Path = Path("/")) -> list[dict[str, str]]:
    devices = root / "sys/bus/pci/devices"
    found: list[dict[str, str]] = []
    if not devices.is_dir():
        return found
    for path in sorted(devices.iterdir()):
        vendor = read_text(path / "vendor").lower()
        device = read_text(path / "device").lower()
        if vendor and device:
            found.append({"bdf": path.name, "vendor": vendor, "device": device})
    return found


def wait_for_gpu(timeout: int) -> list[dict[str, str]]:
    deadline = time.monotonic() + timeout
    while True:
        devices = pci_inventory()
        if any(item["vendor"] == "0x1002" and item["device"] in GPU_IDS for item in devices):
            return devices
        if time.monotonic() >= deadline:
            return devices
        time.sleep(min(1.0, max(0.0, deadline - time.monotonic())))


def parse_check_output(output: str) -> list[dict[str, str]]:
    checks: list[dict[str, str]] = []
    for line in output.splitlines():
        match = STATUS_RE.match(line)
        if match:
            checks.append({"status": match.group(1), "message": match.group(2)})
    return checks


def count_status(checks: list[dict[str, str]]) -> dict[str, int]:
    return {
        status: sum(1 for item in checks if item["status"] == status)
        for status in ("PASS", "WARN", "FAIL")
    }


def kernel_config() -> str:
    compressed = Path("/proc/config.gz")
    if compressed.is_file():
        try:
            with gzip.open(compressed, "rt", encoding="utf-8", errors="replace") as stream:
                return stream.read()
        except OSError as exc:
            return f"Could not read /proc/config.gz: {exc}\n"
    config = Path("/boot") / f"config-{platform.release()}"
    return read_text(config) or f"Kernel configuration unavailable: checked {compressed} and {config}\n"


def firmware_inventory() -> list[str]:
    files: set[str] = set()
    for base in (Path("/lib/firmware/amdgpu"), Path("/usr/lib/firmware/amdgpu")):
        try:
            files.update(
                str(path) for path in base.glob("vega20_*")
                if path.is_file() or path.is_symlink()
            )
        except OSError:
            continue
    return sorted(files)


def save_command(run_dir: Path, name: str, result: dict[str, Any]) -> None:
    text = result.get("stdout", "")
    stderr = result.get("stderr", "")
    if stderr:
        text += "\n--- stderr ---\n" + stderr
    if not result.get("available", True):
        text = result.get("stderr", "Command unavailable") + "\n"
    (run_dir / name).write_text(text, encoding="utf-8", errors="replace")


def make_summary(document: dict[str, Any]) -> str:
    counts = document["counts"]
    gpu = document.get("gpu")
    lines = [
        "MI50 BRING-UP DIAGNOSTICS",
        f"Run: {document['run_id']}",
        f"Created: {document['created_utc']}",
        f"Host: {document['host']['hostname']} / {document['host']['kernel']} / {document['host']['machine']}",
        f"Board: {document['host']['device_tree_model'] or 'unknown'}",
        f"GPU: {gpu['bdf'] + ' ' + gpu['vendor'] + ':' + gpu['device'] if gpu else 'not detected'}",
        "",
    ]
    for item in document["checks"]:
        lines.append(f"[{item['status']}] {item['message']}")
    lines.extend([
        "",
        f"Counts: PASS={counts['PASS']} WARN={counts['WARN']} FAIL={counts['FAIL']}",
        "",
        SENSITIVE_WARNING,
    ])
    return "\n".join(lines) + "\n"


# Rusticl offers no device unless a driver is enabled; radeonsi is the MI50's.
OPENCL_ENV = {"RUSTICL_ENABLE": "radeonsi"}
OPENCL_DEVICE = re.compile(r"radeonsi|vega ?20|gfx906", re.IGNORECASE)


def opencl_check(result: dict[str, Any], gpu: dict[str, Any] | None) -> dict[str, str] | None:
    """One check line for OpenCL through Mesa Rusticl. A missing device is a
    WARN, not a FAIL: OpenCL is an extra compute path, and amdgpu may not be
    bound (for example while the BAR guard holds it back)."""
    if not result.get("available"):
        return {"status": "WARN", "message": "OpenCL: clinfo is not installed"}
    if gpu is None:
        return None
    device = next((line.strip() for line in result.get("stdout", "").splitlines()
                   if OPENCL_DEVICE.search(line)), None)
    if device:
        return {"status": "PASS", "message": f"OpenCL (Rusticl) lists the MI50: {device}"}
    return {"status": "WARN",
            "message": "OpenCL (Rusticl) lists no radeonsi device; check that amdgpu is bound "
                       "(see 17-opencl.txt and 06-dmesg.txt)"}


def collect(check_script: Path, wait_seconds: int, output_root: Path) -> dict[str, Any]:
    pci = wait_for_gpu(wait_seconds)
    model = read_text(Path("/proc/device-tree/model"))
    compatible = read_text(Path("/proc/device-tree/compatible"))
    board_ok = "rk3588" in (model + " " + compatible).lower()
    gpu = next((
        item for item in pci
        if item["vendor"] == "0x1002" and item["device"] in GPU_IDS
    ), None)

    captures = {
        "01-uname.txt": command(["uname", "-a"]),
        "02-os-release.txt": {
            "available": True, "returncode": 0,
            "stdout": read_text(Path("/etc/os-release")) + "\n", "stderr": "",
        },
        "03-boot-args.txt": {
            "available": True, "returncode": 0,
            "stdout": read_text(Path("/proc/cmdline")) + "\n", "stderr": "",
        },
        "04-pci-inventory.txt": command(["lspci", "-D", "-nnvv"], timeout=45),
        "05-pcie-tree.txt": command(["lspci", "-tv"], timeout=30),
        "06-dmesg.txt": command(["dmesg", "--color=never"], timeout=30),
        "07-kernel-journal.txt": command(["journalctl", "-k", "-b", "--no-pager"], timeout=45),
        "08-lsmod.txt": command(["lsmod"]),
        "09-amdgpu-module.txt": command(["modinfo", "amdgpu"]),
        "11-vulkan.txt": command(["vulkaninfo", "--summary"], timeout=60),
        "12-rocminfo.txt": command(["rocminfo"], timeout=90),
        "17-opencl.txt": command(["clinfo", "--list"], timeout=60, env_overrides=OPENCL_ENV),
    }

    try:
        checked = subprocess.run(
            [str(check_script)], text=True, errors="replace",
            capture_output=True, timeout=180, check=False,
            env={**os.environ, "HSA_USERPTR_FOR_PAGED_MEM": "0"},
        )
        check_output = checked.stdout + (("\n--- stderr ---\n" + checked.stderr) if checked.stderr else "")
        check_exit = checked.returncode
    except FileNotFoundError:
        check_output = f"Diagnostic script not found: {check_script}\n"
        check_exit = 127
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout or ""
        err = exc.stderr or ""
        if isinstance(out, bytes):
            out = out.decode("utf-8", errors="replace")
        if isinstance(err, bytes):
            err = err.decode("utf-8", errors="replace")
        check_output = f"check-mi50.sh timed out after 180s\n{out}\n{err}"
        check_exit = 124

    checks = parse_check_output(check_output)

    # VBIOS identity. The ROM backup stays in /var/lib/mi50-bringup/vbios,
    # outside the report directory, so a shared report never carries AMD's
    # proprietary firmware; the report holds only part number and SHA-256.
    vbios_script = check_script.with_name("mi50-vbios-identify.py")
    vbios_result: dict[str, Any] = {"error": f"not run: {vbios_script} missing"}
    if vbios_script.is_file():
        identified = command([sys.executable, str(vbios_script), "--json"], timeout=30)
        try:
            vbios_result = json.loads(identified.get("stdout") or "")
        except json.JSONDecodeError:
            vbios_result = {"error": "VBIOS identification produced no JSON",
                            "stdout": identified.get("stdout", ""), "stderr": identified.get("stderr", "")}
    checks.extend(vbios_result.get("checks", []))
    if "error" in vbios_result:
        checks.append({"status": "WARN", "message": f"VBIOS identification: {vbios_result['error']}"})
    if not board_ok:
        checks.insert(0, {
            "status": "FAIL" if model or compatible else "WARN",
            "message": f"Board identity: expected RK3588; model={model or 'unavailable'}",
        })
    else:
        checks.insert(0, {"status": "PASS", "message": f"Board identity: {model}"})
    if check_exit not in (0, 1, 2):
        checks.append({"status": "FAIL", "message": f"check-mi50.sh did not complete normally (exit {check_exit})"})
    elif not checks:
        checks.append({"status": "FAIL", "message": "check-mi50.sh produced no parseable PASS/WARN/FAIL checks"})

    opencl = opencl_check(captures["17-opencl.txt"], gpu)
    if opencl:
        checks.append(opencl)

    firmware = firmware_inventory()
    checks.append({
        "status": "PASS" if firmware else "FAIL",
        "message": f"Vega20 firmware files found: {len(firmware)}" if firmware else "No vega20_* firmware files found under /lib/firmware or /usr/lib/firmware",
    })
    config = kernel_config()
    config_values = {}
    for option in ("CONFIG_DRM_AMDGPU", "CONFIG_DRM_AMDGPU_USERPTR", "CONFIG_HSA_AMD", "CONFIG_HSA_AMD_SVM"):
        match = re.search(rf"(?m)^{option}=(.*)$", config)
        config_values[option] = match.group(1) if match else "not_set_or_unavailable"

    document: dict[str, Any] = {
        "schema": SCHEMA,
        "run_id": datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + f"-{os.getpid()}",
        "created_utc": datetime.now(timezone.utc).isoformat(),
        "host": {
            "hostname": platform.node(),
            "kernel": platform.release(),
            "machine": platform.machine(),
            "python": platform.python_version(),
            "device_tree_model": model,
            "device_tree_compatible": compatible,
            "boot_args": read_text(Path("/proc/cmdline")),
        },
        "gpu": gpu,
        "pci_devices": pci,
        "kernel_config": config_values,
        "firmware_files": firmware,
        "vbios": vbios_result,
        "source_manifest": {},
        "check_script_exit": check_exit,
        "checks": checks,
        "counts": count_status(checks),
        "privacy_warning": SENSITIVE_WARNING,
    }
    manifest = Path("/etc/mi50-bringup-image.json")
    if manifest.is_file():
        try:
            document["source_manifest"] = json.loads(manifest.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            document["source_manifest"] = {"error": "image source manifest could not be parsed"}

    output_root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if output_root.is_symlink():
        raise RuntimeError(f"Refusing a symlink as report root: {output_root}")
    run_dir = output_root / document["run_id"]
    run_dir.mkdir(mode=0o700)
    for name, result in captures.items():
        save_command(run_dir, name, result)
    (run_dir / "10-kernel-config.txt").write_text(config, encoding="utf-8")
    (run_dir / "13-check-mi50.txt").write_text(check_output, encoding="utf-8", errors="replace")
    (run_dir / "14-device-tree.txt").write_text(
        f"model: {model}\ncompatible: {compatible}\n", encoding="utf-8"
    )
    (run_dir / "15-firmware.txt").write_text("\n".join(firmware) + "\n", encoding="utf-8")
    (run_dir / "16-vbios.json").write_text(json.dumps(vbios_result, indent=2) + "\n", encoding="utf-8")
    document["report_directory"] = str(run_dir)
    (run_dir / "results.json").write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
    (run_dir / "summary.txt").write_text(make_summary(document), encoding="utf-8")
    for path in run_dir.iterdir():
        path.chmod(0o600)
    latest = output_root / "latest"
    temporary = output_root / f".latest-{os.getpid()}"
    if latest.exists() and not latest.is_symlink():
        raise RuntimeError(f"Refusing to replace non-symlink latest path: {latest}")
    try:
        temporary.symlink_to(run_dir.name)
        os.replace(temporary, latest)
    finally:
        if temporary.is_symlink():
            temporary.unlink()
    return document


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-script", type=Path, default=Path(__file__).with_name("check-mi50.sh"))
    parser.add_argument("--output-root", type=Path, default=Path("/var/log/mi50-bringup"))
    parser.add_argument("--wait-for-gpu", type=int, default=12,
                        help="seconds to wait for PCIe enumeration (0–60)")
    parser.add_argument("--quiet", action="store_true",
                        help="write report files without printing the summary")
    args = parser.parse_args()
    if not 0 <= args.wait_for_gpu <= 60:
        parser.error("--wait-for-gpu must be between 0 and 60")
    if not args.check_script.is_file():
        print(f"mi50-bringup: missing check script: {args.check_script}", file=sys.stderr)
        return 2
    os.umask(0o077)
    try:
        document = collect(args.check_script.resolve(), args.wait_for_gpu, args.output_root)
    except Exception as exc:
        print(f"mi50-bringup: collection failed: {exc}", file=sys.stderr)
        return 2
    if not args.quiet:
        print(make_summary(document), end="")
        print(f"Reports: {document['report_directory']}")
    # Hardware FAILs are recorded in the JSON. Collection success is separate
    # from hardware success so systemd can preserve a failed diagnostic report.
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
