#!/usr/bin/env python3
"""Read-only PCI/BAR/VBIOS inventory and isolated Vega20 BAR5 register probe.

The optional BAR5 probe reads only the Vega20 VF-detection register. Its child
process is isolated from the collector so a userspace MMIO fault is recorded
without discarding the already-synced baseline report.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
from typing import Any

# Pinned Linux 6.18.70 Vega20 register derivation:
# vega20_ip_offset.h: NBIO_BASE__INST0_SEG2 = 0x0d20
# nbio_7_4_offset.h:  mmRCC_IOV_FUNC_IDENTIFIER = 0x00c5, BASE_IDX 2
# RREG32_SOC15(NBIO, 0, ...) therefore reads dword index 0x0de5.
NBIO_BASE_INST0_SEG2 = 0x0D20
MMRCC_IOV_FUNC_IDENTIFIER = 0x00C5
VF_REGISTER_INDEX = NBIO_BASE_INST0_SEG2 + MMRCC_IOV_FUNC_IDENTIFIER
VF_REGISTER_BAR5_OFFSET = VF_REGISTER_INDEX * 4
PCI_COMMAND_MEMORY = 0x0002
PCI_COMMAND_MASTER = 0x0004
IORESOURCE_MEM = 0x00000200
MAX_VBIOS_BYTES = 2 * 1024 * 1024
BAR5_MAP_BYTES = 0x4000


def read_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return None


def parse_resource_table(path: Path) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    try:
        lines = path.read_text(encoding="ascii", errors="replace").splitlines()
    except OSError:
        return rows
    for index, line in enumerate(lines):
        fields = line.split()
        if len(fields) < 3:
            continue
        try:
            start, end, flags = (int(value, 0) for value in fields[:3])
        except ValueError:
            continue
        rows.append({
            "index": index,
            "start": start,
            "end": end,
            "flags": flags,
            "size_bytes": end - start + 1 if start and end >= start else 0,
            "assigned": bool(start and end >= start and flags),
            "raw": line,
        })
    return rows


def parse_resize_mask(raw: str | None) -> dict[str, Any]:
    if raw is None:
        return {"available": False, "raw": None, "mask": None, "sizes": []}
    # Linux pci-sysfs prints this mask as 16 hex digits without a 0x prefix.
    try:
        mask = int(raw.removeprefix("0x").removeprefix("0X"), 16)
    except ValueError:
        return {"available": True, "raw": raw, "mask": None, "sizes": [], "error": "invalid mask"}
    sizes = [
        {"bit": bit, "mib": 1 << bit, "bytes": (1 << bit) * 1024 * 1024}
        for bit in range(32) if mask & (1 << bit)
    ]
    return {
        "available": True,
        "raw": raw,
        "mask": mask,
        "sizes": sizes,
        "supports_256mib": bool(mask & (1 << 8)),
        "size_selector_for_256mib": 8,
    }


def parse_pci_command(config_path: Path) -> dict[str, Any]:
    try:
        with config_path.open("rb") as stream:
            header = stream.read(6)
    except OSError as exc:
        return {"available": False, "error": str(exc)}
    if len(header) < 6:
        return {"available": False, "error": "PCI config read shorter than 6 bytes"}
    command = struct.unpack_from("<H", header, 4)[0]
    return {
        "available": True,
        "raw": command,
        "hex": f"0x{command:04x}",
        "memory_enabled": bool(command & PCI_COMMAND_MEMORY),
        "bus_master_enabled": bool(command & PCI_COMMAND_MASTER),
    }


def parse_pci_rom(data: bytes) -> dict[str, Any]:
    result: dict[str, Any] = {
        "size_bytes": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "option_rom_signature": data[:2].hex() if len(data) >= 2 else None,
        "pcir": None,
        "board_part_numbers": sorted(set(re.findall(
            rb"113-[A-Z0-9-]{6,}", data
        ))),
    }
    if len(data) < 0x1A or data[:2] != b"\x55\xaa":
        result["parse_status"] = "no standard PCI option-ROM header"
        result["board_part_numbers"] = [
            item.decode("ascii", errors="replace") for item in result["board_part_numbers"]
        ]
        return result
    pcir_offset = struct.unpack_from("<H", data, 0x18)[0]
    if pcir_offset + 0x16 > len(data) or data[pcir_offset:pcir_offset + 4] != b"PCIR":
        result["parse_status"] = "PCI option-ROM header present; PCIR structure unavailable"
    else:
        vendor, device = struct.unpack_from("<HH", data, pcir_offset + 4)
        image_length = struct.unpack_from("<H", data, pcir_offset + 0x10)[0] * 512
        result["pcir"] = {
            "offset": pcir_offset,
            "vendor_id": f"0x{vendor:04x}",
            "device_id": f"0x{device:04x}",
            "image_length_bytes": image_length,
            "code_type": data[pcir_offset + 0x14],
            "last_image": bool(data[pcir_offset + 0x15] & 0x80),
        }
        result["parse_status"] = "PCI option-ROM / PCIR header parsed"
    result["board_part_numbers"] = [
        item.decode("ascii", errors="replace") for item in result["board_part_numbers"]
    ]
    return result


def read_debugfs_blob(stream: Any, max_bytes: int = MAX_VBIOS_BYTES) -> tuple[bytes | None, str]:
    """Read a debugfs blob by content length; debugfs_create_blob may have i_size == 0."""
    data = stream.read(max_bytes + 1)
    if not data:
        return None, "empty"
    if len(data) > max_bytes:
        return None, "oversize"
    return data, "ok"


def ensure_debugfs_readonly(root: Path) -> dict[str, Any]:
    """Mount debugfs read-only on the real target if it is not already mounted."""
    mountpoint = root / "sys/kernel/debug"
    if root != Path("/"):
        return {"status": "fixture-root; mount not attempted"}
    try:
        if not mountpoint.is_dir():
            return {"status": "unavailable", "reason": "debugfs mountpoint directory is absent"}
        if os.path.ismount(mountpoint):
            return {"status": "already-mounted", "mount_readonly": None}
        result = subprocess.run(
            ["mount", "-t", "debugfs", "-o", "ro", "debugfs", str(mountpoint)],
            text=True, errors="replace", capture_output=True, timeout=10, check=False,
        )
        if result.returncode != 0:
            return {
                "status": "mount-failed",
                "returncode": result.returncode,
                "stderr": result.stderr.strip()[-1000:],
                "note": "No read/write mount fallback is attempted.",
            }
        return {
            "status": "mounted-read-only" if os.path.ismount(mountpoint) else "mount-command-returned-but-not-mounted",
            "mount_readonly": True,
        }
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {"status": "mount-failed", "reason": f"{type(exc).__name__}: {exc}"}


def debugfs_mount_readonly(root: Path) -> bool | None:
    if root != Path("/"):
        return None
    try:
        for line in (root / "proc/self/mountinfo").read_text(encoding="utf-8").splitlines():
            fields = line.split()
            if len(fields) < 10 or fields[4] != "/sys/kernel/debug" or "-" not in fields:
                continue
            separator = fields.index("-")
            if separator + 1 < len(fields) and fields[separator + 1] == "debugfs":
                return "ro" in fields[5].split(",")
    except OSError:
        return None
    return None


def collect_snapshot(bdf: str, root: Path, output_dir: Path) -> dict[str, Any]:
    output_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    device = root / "sys/bus/pci/devices" / bdf
    if not device.is_dir():
        return {"bdf": bdf, "status": "device sysfs path missing", "device_path": str(device)}

    resources = parse_resource_table(device / "resource")
    bars = {str(row["index"]): row for row in resources if row["index"] < 6}
    resize: dict[str, Any] = {}
    for bar in (0, 2):
        resize[f"resource{bar}_resize"] = parse_resize_mask(
            read_text(device / f"resource{bar}_resize")
        )

    rom_attr = device / "rom"
    try:
        rom_stat = rom_attr.stat()
        rom_metadata: dict[str, Any] = {
            "present": True,
            "mode": oct(stat.S_IMODE(rom_stat.st_mode)),
            "sysfs_size_bytes": rom_stat.st_size,
            "read": False,
            "note": "Not read or enabled: PCI ROM sysfs requires a separate write to enable access.",
        }
    except OSError:
        rom_metadata = {
            "present": False,
            "read": False,
            "note": "PCI ROM sysfs attribute is not exposed.",
        }

    debugfs_mount = ensure_debugfs_readonly(root)
    debugfs_root = root / "sys/kernel/debug/dri"
    debugfs_mount["mount_readonly"] = debugfs_mount_readonly(root) if debugfs_mount.get("status") in {"already-mounted", "mounted-read-only"} else debugfs_mount.get("mount_readonly")
    cached_roms: list[dict[str, Any]] = []
    if debugfs_root.is_dir():
        for rom_path in sorted(debugfs_root.glob("*/amdgpu_vbios")):
            card = rom_path.parent.name
            item: dict[str, Any] = {"path": str(rom_path), "card": card}
            try:
                try:
                    inode_size = rom_path.stat().st_size
                except OSError:
                    inode_size = None
                item["reported_inode_size_bytes"] = inode_size
                # debugfs_create_blob() uses debugfs_create_file_unsafe() and
                # does not set inode i_size in this pinned kernel. Read the
                # bounded blob content instead of treating stat().st_size==0
                # as an empty BIOS.
                with rom_path.open("rb") as stream:
                    data, read_status = read_debugfs_blob(stream, MAX_VBIOS_BYTES)
                item["read_status"] = read_status
                if read_status == "empty":
                    item["status"] = "empty cached ROM blob"
                elif read_status == "oversize":
                    item["status"] = "skipped: cached ROM exceeds size safety limit"
                else:
                    item["actual_read_size_bytes"] = len(data)
                    filename = f"17-vbios-cache-{re.sub(r'[^A-Za-z0-9_.-]', '_', card)}.rom"
                    destination = output_dir / filename
                    destination.write_bytes(data)
                    destination.chmod(0o600)
                    item["status"] = "saved read-only cached VBIOS"
                    item["report_file"] = filename
                    item["rom"] = parse_pci_rom(data)
            except OSError as exc:
                item["status"] = f"read failed: {exc}"
            cached_roms.append(item)

    config = parse_pci_command(device / "config")
    vbios_version = read_text(device / "vbios_version")
    result: dict[str, Any] = {
        "bdf": bdf,
        "device_path": str(device),
        "pci_command": config,
        "bars": {f"BAR{index}": bars.get(str(index)) for index in (0, 2, 5)},
        "resource_table": resources,
        "resizable_bar": resize,
        "vbios_version": vbios_version,
        "pci_rom_sysfs": rom_metadata,
        "amdgpu_vbios_debugfs": {
            "mount": debugfs_mount,
            "directory_present": debugfs_root.is_dir(),
            "cached_roms": cached_roms,
        },
        "register_derivation": {
            "vega20_ip_offset_header": "drivers/gpu/drm/amd/include/vega20_ip_offset.h",
            "nbio_base_inst0_seg2": f"0x{NBIO_BASE_INST0_SEG2:04x}",
            "nbio_7_4_offset_header": "drivers/gpu/drm/amd/include/asic_reg/nbio/nbio_7_4_offset.h",
            "mmRCC_IOV_FUNC_IDENTIFIER": f"0x{MMRCC_IOV_FUNC_IDENTIFIER:04x}",
            "base_index": 2,
            "dword_register_index": f"0x{VF_REGISTER_INDEX:04x}",
            "bar5_byte_offset": f"0x{VF_REGISTER_BAR5_OFFSET:04x}",
        },
        "policy": {
            "no_pci_rom_enable_write": True,
            "no_bar_resize_write": True,
            "no_vbios_flash": True,
        },
    }
    output_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    (output_dir / "16-pci-vbios.json").write_text(
        json.dumps(result, indent=2) + "\n", encoding="utf-8"
    )
    return result


def read_bar5_register(resource_path: Path) -> dict[str, Any]:
    """Read the one known VF-detection register from a read-only BAR5 mapping."""
    fd = os.open(resource_path, os.O_RDONLY | getattr(os, "O_CLOEXEC", 0))
    try:
        size = os.fstat(fd).st_size
        if size < VF_REGISTER_BAR5_OFFSET + 4:
            return {
                "status": "unavailable",
                "reason": f"resource5 mmap length {size} is smaller than required offset",
            }
        mapping = mmap.mmap(
            fd, BAR5_MAP_BYTES, flags=mmap.MAP_SHARED, prot=mmap.PROT_READ
        )
        try:
            value = struct.unpack_from("<I", mapping, VF_REGISTER_BAR5_OFFSET)[0]
        finally:
            mapping.close()
    finally:
        os.close(fd)
    return {
        "status": "read",
        "register": "mmRCC_IOV_FUNC_IDENTIFIER",
        "dword_register_index": f"0x{VF_REGISTER_INDEX:04x}",
        "bar5_byte_offset": f"0x{VF_REGISTER_BAR5_OFFSET:04x}",
        "value": f"0x{value:08x}",
        "all_ones": value == 0xffffffff,
        "vf_bit": bool(value & 1),
        "iov_bit": bool(value & 0x80000000),
        "read_only": True,
    }


def isolated_bar5_probe(bdf: str, root: Path, timeout: int) -> dict[str, Any]:
    device = root / "sys/bus/pci/devices" / bdf
    if not device.is_dir():
        return {"status": "skipped", "reason": "PCI sysfs device path missing", "bdf": bdf}
    command = parse_pci_command(device / "config")
    if not command.get("available") or not command.get("memory_enabled"):
        return {"status": "skipped", "reason": "PCI memory decoding is not confirmed enabled"}
    rows = parse_resource_table(device / "resource")
    bar5 = next((row for row in rows if row["index"] == 5), None)
    if not bar5 or not bar5["assigned"] or not (bar5["flags"] & IORESOURCE_MEM):
        return {"status": "skipped", "reason": "BAR5 is not assigned as a memory resource"}
    resource_path = device / "resource5"
    if not resource_path.is_file():
        return {"status": "unavailable", "reason": "resource5 sysfs file is absent"}
    try:
        result = subprocess.run(
            [
                sys.executable, str(Path(__file__).resolve()),
                "_probe-resource", "--resource", str(resource_path),
            ],
            text=True, errors="replace", capture_output=True,
            timeout=timeout, check=False,
        )
    except subprocess.TimeoutExpired:
        return {
            "status": "timeout",
            "reason": f"isolated BAR5 reader exceeded {timeout} seconds",
            "bdf": bdf,
        }
    if result.returncode < 0:
        return {
            "status": "child-signal",
            "signal": -result.returncode,
            "reason": "isolated userspace MMIO reader terminated by a signal",
            "bdf": bdf,
            "stderr": result.stderr.strip(),
        }
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError:
        return {
            "status": "child-error",
            "returncode": result.returncode,
            "stdout": result.stdout[-2000:],
            "stderr": result.stderr[-2000:],
        }
    if result.returncode != 0 and payload.get("status") == "read":
        payload["status"] = "child-error"
    payload["bdf"] = bdf
    payload["pci_memory_enabled"] = True
    payload["bar5_start"] = f"0x{bar5['start']:x}"
    payload["bar5_end"] = f"0x{bar5['end']:x}"
    payload["bar5_flags"] = f"0x{bar5['flags']:x}"
    return payload


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    snapshot = sub.add_parser("snapshot", help="collect read-only PCI/BAR/VBIOS metadata")
    snapshot.add_argument("--bdf", required=True)
    snapshot.add_argument("--root", type=Path, default=Path("/"))
    snapshot.add_argument("--output-dir", type=Path, required=True)

    probe = sub.add_parser("probe-bar5", help="isolated read-only Vega20 VF-register probe")
    probe.add_argument("--bdf", required=True)
    probe.add_argument("--root", type=Path, default=Path("/"))
    probe.add_argument("--timeout", type=int, default=8)

    child = sub.add_parser("_probe-resource", help=argparse.SUPPRESS)
    child.add_argument("--resource", type=Path, required=True)

    args = parser.parse_args()
    if args.command == "snapshot":
        result = collect_snapshot(args.bdf, args.root, args.output_dir)
    elif args.command == "probe-bar5":
        result = isolated_bar5_probe(args.bdf, args.root, args.timeout)
    else:
        try:
            result = read_bar5_register(args.resource)
        except (OSError, ValueError, BufferError, MemoryError) as exc:
            result = {"status": "unavailable", "error": f"{type(exc).__name__}: {exc}"}
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
