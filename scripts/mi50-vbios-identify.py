#!/usr/bin/env python3
"""Identify, and back up, the VBIOS of every Vega 20 card. Read-only.

For each MI50-class card this reads the card's own expansion ROM through
sysfs, records its part number, version string, size and SHA-256, reads the
Resizable BAR capability from config space, and matches the part number
against the VBIOS table in docs/HARDWARE.md#vbios.

Nothing is written to the card. Reading the ROM needs the kernel to enable
ROM decoding for the duration of the read (writing "1" and then "0" to the
sysfs rom file); that toggles a PCI config bit and does not touch the ROM.

The backup copy is AMD's proprietary firmware. It is kept outside the
bring-up report directory (default /var/lib/mi50-bringup/vbios, mode 0700) so
that sharing a report never redistributes it.

Exit status: 0 = every card was identified, 1 = a card could not be read or
identified, 2 = no Vega 20 card found.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
from typing import Any

GPU_IDS = {"0x66a0", "0x66a1", "0x66a2", "0x66a3", "0x66a7", "0x66af"}
REBAR_CAP_ID = 0x0015
RESIZE_256_MIB_BIT = 8

# docs/HARDWARE.md#vbios (community comparison: evilJazz MI50_32GB_VBIOS gist).
# The source publishes no ROM checksums, so matching is by part number only.
KNOWN_VBIOS = {
    "113-D1631711-100": {
        "card": "AMD MI50 32 GB (2021)", "resizable_bar": False, "bar0": "16 GiB",
        "rk3588": "can't work: BAR0 fits no window and can't be shrunk; reflash a VBIOS with Resizable BAR",
    },
    "113-D1631700-111": {
        "card": "AMD MI50 32 GB (2020)", "resizable_bar": True, "bar0": "32 GiB",
        "rk3588": "shrink BAR0 to 256 MiB before amdgpu binds",
    },
    "113-D1640200-043": {
        "card": "Radeon Pro V420 32 GB", "resizable_bar": True, "bar0": "32 GiB",
        "rk3588": "shrink BAR0 to 256 MiB before amdgpu binds; display output, 178 W cap",
    },
    "113-D163A1XT-045": {
        "card": "Apple Radeon Pro VII 32 GB", "resizable_bar": True, "bar0": "32 GiB",
        "rk3588": "shrink BAR0 to 256 MiB before amdgpu binds; PCIe Gen 3, 300 W cap",
    },
}
PART_RE = re.compile(rb"113-[A-Z0-9]{4,10}-[A-Z0-9]{2,4}")
VERSION_RE = re.compile(rb"016\.004\.000\.\d{3}\.\d{6}")


def read_small(path: Path) -> str:
    try:
        return path.read_text(encoding="ascii", errors="replace").strip()
    except OSError:
        return ""


def rebar_capability(config: bytes) -> bool | None:
    """Walk the PCIe extended capability list; None if it is not readable."""
    if len(config) < 0x104:
        return None
    offset, seen = 0x100, set()
    while offset and offset not in seen and offset + 4 <= len(config):
        seen.add(offset)
        header = int.from_bytes(config[offset:offset + 4], "little")
        if header in (0, 0xFFFFFFFF):
            return False
        if header & 0xFFFF == REBAR_CAP_ID:
            return True
        offset = (header >> 20) & 0xFFC
    return False


def bar0(resource: str) -> dict[str, Any]:
    fields = resource.splitlines()[0].split() if resource else []
    if len(fields) < 3:
        return {"state": "unreadable"}
    start, end, flags = (int(value, 16) for value in fields[:3])
    if flags == 0:
        return {"state": "absent"}
    size = end - start + 1
    return {"state": "assigned" if start else "unassigned", "start": hex(start), "size_bytes": size}


def enable_rom(dev: Path, enabled: bool) -> None:
    (dev / "rom").write_text("1" if enabled else "0", encoding="ascii")


def read_rom(dev: Path) -> bytes:
    enable_rom(dev, True)
    try:
        return (dev / "rom").read_bytes()
    finally:
        enable_rom(dev, False)


def parse_rom(rom: bytes) -> dict[str, Any]:
    info: dict[str, Any] = {"size_bytes": len(rom), "sha256": hashlib.sha256(rom).hexdigest()}
    info["signature_ok"] = rom[:2] == b"\x55\xaa"
    if info["signature_ok"] and len(rom) >= 0x1A:
        info["image_length_bytes"] = rom[2] * 512
        pcir = int.from_bytes(rom[0x18:0x1A], "little")
        if pcir + 8 <= len(rom) and rom[pcir:pcir + 4] == b"PCIR":
            info["pcir_vendor"] = f"0x{int.from_bytes(rom[pcir + 4:pcir + 6], 'little'):04x}"
            info["pcir_device"] = f"0x{int.from_bytes(rom[pcir + 6:pcir + 8], 'little'):04x}"
    part = PART_RE.search(rom)
    version = VERSION_RE.search(rom)
    info["part_number"] = part.group(0).decode("ascii") if part else None
    info["version"] = version.group(0).decode("ascii") if version else None
    return info


def assess(card: dict[str, Any]) -> list[dict[str, str]]:
    bdf, checks = card["bdf"], []
    rom = card.get("rom", {})
    part = rom.get("part_number")
    known = KNOWN_VBIOS.get(part or "")
    if "error" in rom:
        checks.append({"status": "FAIL", "message": f"{bdf}: VBIOS could not be read: {rom['error']}"})
    elif not rom.get("signature_ok"):
        checks.append({"status": "FAIL", "message": f"{bdf}: ROM read returned no valid 0x55AA image ({rom.get('size_bytes', 0)} bytes)"})
    elif not part:
        checks.append({"status": "WARN", "message": f"{bdf}: VBIOS read (sha256 {rom['sha256'][:16]}), but no 113- part number was found"})
    elif known:
        status = "PASS" if known["resizable_bar"] else "FAIL"
        checks.append({"status": status, "message": f"{bdf}: VBIOS {part} ({known['card']}, version {rom.get('version') or 'unknown'}): {known['rk3588']}"})
    else:
        checks.append({"status": "WARN", "message": f"{bdf}: VBIOS {part} (version {rom.get('version') or 'unknown'}) is not in docs/HARDWARE.md#vbios"})

    cap = card.get("resizable_bar_capability")
    if cap is None:
        checks.append({"status": "WARN", "message": f"{bdf}: extended config space unreadable (run as root); Resizable BAR capability unknown"})
    elif known and cap != known["resizable_bar"]:
        checks.append({"status": "WARN", "message": f"{bdf}: Resizable BAR capability is {'present' if cap else 'absent'}, but {part} is documented {'with' if known['resizable_bar'] else 'without'} it"})
    resize = card.get("resource0_resize")
    if cap and resize is not None:
        if card.get("resize_256_mib_supported"):
            checks.append({"status": "PASS", "message": f"{bdf}: Resizable BAR offers 256 MiB (bitmask {resize})"})
        else:
            checks.append({"status": "FAIL", "message": f"{bdf}: Resizable BAR does not offer 256 MiB (bitmask {resize})"})
    return checks


def backup(rom: bytes, info: dict[str, Any], bdf: str, backup_dir: Path) -> str:
    backup_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    if backup_dir.is_symlink():
        raise RuntimeError(f"refusing a symlink backup directory: {backup_dir}")
    backup_dir.chmod(0o700)
    part = info.get("part_number") or "unknown-part"
    target = backup_dir / f"{bdf.replace(':', '-')}-{part}-{info['sha256'][:12]}.rom"
    if not target.exists():
        temporary = target.with_suffix(".tmp")
        temporary.write_bytes(rom)
        temporary.chmod(0o600)
        temporary.replace(target)
    return str(target)


def identify(sysfs: Path, backup_dir: Path | None) -> dict[str, Any]:
    cards = []
    for dev in sorted((sysfs / "bus/pci/devices").glob("*")):
        if read_small(dev / "vendor") != "0x1002" or read_small(dev / "device") not in GPU_IDS:
            continue
        card: dict[str, Any] = {
            "bdf": dev.name,
            "device": read_small(dev / "device"),
            "subsystem": f"{read_small(dev / 'subsystem_vendor')}:{read_small(dev / 'subsystem_device')}",
            "bar0": bar0(read_small(dev / "resource")),
        }
        try:
            card["resizable_bar_capability"] = rebar_capability((dev / "config").read_bytes())
        except OSError:
            card["resizable_bar_capability"] = None
        resize = read_small(dev / "resource0_resize") if (dev / "resource0_resize").exists() else None
        card["resource0_resize"] = resize
        if resize is not None and re.fullmatch(r"(0x)?[0-9a-fA-F]+", resize):
            card["resize_256_mib_supported"] = bool((int(resize, 16) >> RESIZE_256_MIB_BIT) & 1)
        try:
            rom = read_rom(dev)
            card["rom"] = parse_rom(rom)
            if backup_dir is not None and card["rom"]["signature_ok"]:
                card["rom"]["backup"] = backup(rom, card["rom"], dev.name, backup_dir)
        except (OSError, RuntimeError) as exc:
            card["rom"] = {"error": str(exc)}
        card["checks"] = assess(card)
        cards.append(card)
    return {"schema": "mi50-vbios-identify-v1", "cards": cards,
            "checks": [check for card in cards for check in card["checks"]]}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sysfs-root", type=Path, default=Path("/sys"))
    parser.add_argument("--backup-dir", type=Path, default=Path("/var/lib/mi50-bringup/vbios"))
    parser.add_argument("--no-backup", action="store_true", help="identify only; keep no ROM copy")
    parser.add_argument("--json", action="store_true", help="print the full JSON result")
    args = parser.parse_args()
    result = identify(args.sysfs_root, None if args.no_backup else args.backup_dir)
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        for check in result["checks"]:
            print(f"  [{check['status']}] {check['message']}")
        for card in result["cards"]:
            if card.get("rom", {}).get("backup"):
                print(f"  VBIOS backup (proprietary AMD firmware; do not share): {card['rom']['backup']}")
    if not result["cards"]:
        if not args.json:
            print("  [FAIL] no Vega 20 card found", file=sys.stderr)
        return 2
    unreadable = any("error" in c["rom"] or not c["rom"].get("signature_ok") or not c["rom"].get("part_number")
                     for c in result["cards"])
    return 1 if unreadable else 0


if __name__ == "__main__":
    sys.exit(main())
