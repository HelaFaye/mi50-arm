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



def sync_report(run_dir: Path, output_root: Path) -> None:
    """Flush the report payload and directory entries before the optional MMIO probe."""
    for path in run_dir.iterdir():
        if path.is_file() and not path.is_symlink():
            fd = os.open(path, os.O_RDONLY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
    for directory in (run_dir, output_root):
        fd = os.open(directory, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    os.sync()


def run_pci_helper(arguments: list[str], timeout: int = 20) -> dict[str, Any]:
    helper = Path(__file__).with_name("mi50-bringup-pci.py")
    try:
        result = subprocess.run(
            [sys.executable, str(helper), *arguments],
            text=True, errors="replace", capture_output=True,
            timeout=timeout, check=False,
        )
    except subprocess.TimeoutExpired:
        return {"status": "helper-timeout", "reason": f"helper exceeded {timeout}s"}
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError:
        return {
            "status": "helper-error",
            "returncode": result.returncode,
            "stdout": result.stdout[-2000:],
            "stderr": result.stderr[-2000:],
        }
    if result.returncode != 0:
        payload["helper_returncode"] = result.returncode
        payload["helper_stderr"] = result.stderr[-2000:]
    return payload


def parse_kernel_vega20_diagnostics(dmesg_text: str) -> dict[str, Any]:
    lines = dmesg_text.splitlines()
    vf_lines = [line.strip() for line in lines if "SR-IOV diagnostic:" in line]
    mcbp_lines = [line.strip() for line in lines if "MCBP diagnostic:" in line]
    pattern = re.compile(
        r"mmRCC_IOV_FUNC_IDENTIFIER\[0x([0-9a-f]+)\]=0x([0-9a-f]+).*?"
        r"all_ones=(\d+)\s+VF=(\d+)\s+IOV=(\d+).*?"
        r"PCI_COMMAND_status=(-?\d+)\s+PCI_COMMAND=0x([0-9a-f]+)\s+"
        r"Mem=(\d+)\s+BusMaster=(\d+)", re.IGNORECASE,
    )
    parsed = []
    for line in vf_lines:
        match = pattern.search(line)
        if match:
            parsed.append({
                "register_index": "0x" + match.group(1).lower(),
                "value": "0x" + match.group(2).lower(),
                "all_ones": match.group(3) == "1",
                "vf_bit": match.group(4) == "1",
                "iov_bit": match.group(5) == "1",
                "pci_command_status": int(match.group(6)),
                "pci_command": "0x" + match.group(7).lower(),
                "memory_enabled": match.group(8) == "1",
                "bus_master_enabled": match.group(9) == "1",
                "raw_line": line,
            })
    return {
        "raw_register_lines": vf_lines,
        "parsed_register_reads": parsed,
        "mcbp_lines": mcbp_lines,
        "status": "captured" if vf_lines else "diagnostic kernel patch not present or no Vega20 probe line",
    }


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
        "pci_diagnostics": {},
        "kernel_vega20_diagnostics": {"status": "pending"},
        "bar5_userspace_probe": {"status": "baseline-pending"},
        "kernel_config": config_values,
        "firmware_files": firmware,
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
    if gpu:
        document["pci_diagnostics"] = run_pci_helper([
            "snapshot", "--bdf", gpu["bdf"], "--output-dir", str(run_dir)
        ])
    else:
        document["pci_diagnostics"] = {"status": "GPU not enumerated; PCI/VBIOS metadata unavailable"}
    document["kernel_vega20_diagnostics"] = parse_kernel_vega20_diagnostics(
        captures["06-dmesg.txt"].get("stdout", "")
    )
    (run_dir / "18-bar5-probe.json").write_text(
        json.dumps({"status": "not run; baseline report is being synced"}, indent=2) + "\n",
        encoding="utf-8",
    )
    (run_dir / "13-check-mi50.txt").write_text(check_output, encoding="utf-8", errors="replace")
    (run_dir / "14-device-tree.txt").write_text(
        f"model: {model}\ncompatible: {compatible}\n", encoding="utf-8"
    )
    (run_dir / "15-firmware.txt").write_text("\n".join(firmware) + "\n", encoding="utf-8")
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

    # All PCI/sysfs/dmesg/VBIOS metadata and kernel VF/MCBP diagnostics are
    # durable before the optional BAR5 read is attempted.
    sync_report(run_dir, output_root)
    if gpu:
        probe = run_pci_helper(["probe-bar5", "--bdf", gpu["bdf"], "--timeout", "8"], timeout=12)
    else:
        probe = {"status": "skipped", "reason": "GPU was not enumerated"}
    document["bar5_userspace_probe"] = probe
    (run_dir / "18-bar5-probe.json").write_text(json.dumps(probe, indent=2) + "\n", encoding="utf-8")
    if probe.get("status") == "read":
        if probe.get("all_ones"):
            checks.append({"status": "FAIL", "message": "Userspace BAR5 VF-register read returned 0xffffffff; VF bit may be a false positive"})
        elif probe.get("vf_bit"):
            checks.append({"status": "WARN", "message": "Userspace BAR5 VF-register read is live but VF bit 0 is set"})
        else:
            checks.append({"status": "PASS", "message": "Userspace BAR5 VF-register read is live and VF bit 0 is clear"})
    elif probe.get("status") != "skipped":
        checks.append({"status": "WARN", "message": "Userspace BAR5 probe did not yield a register value; see 18-bar5-probe.json"})
    document["counts"] = count_status(checks)
    (run_dir / "results.json").write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
    (run_dir / "summary.txt").write_text(make_summary(document), encoding="utf-8")
    for path in run_dir.iterdir():
        if path.is_file() and not path.is_symlink():
            path.chmod(0o600)
    sync_report(run_dir, output_root)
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
