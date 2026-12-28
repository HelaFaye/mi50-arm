#!/usr/bin/env python3
"""Exercise scripts/mi50-vbios-identify.py against fake sysfs trees.

The ROMs here are synthetic: a 0x55AA header, a PCIR structure and the
part-number/version strings. No AMD firmware is used or stored.
"""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import stat
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("vbios", ROOT / "scripts/mi50-vbios-identify.py")
vbios = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(vbios)

failures = 0


def check(name: str, condition: bool, detail: object = "") -> None:
    global failures
    print(("PASS: " if condition else "FAIL: ") + name)
    if not condition:
        failures += 1
        print(f"  {detail}")


def synthetic_rom(part: str | None, version: str = "016.004.000.064.016969", valid: bool = True) -> bytes:
    rom = bytearray(65536)
    if valid:
        rom[0:3] = b"\x55\xaa\x80"
        rom[0x18:0x1A] = (0x40).to_bytes(2, "little")
        rom[0x40:0x48] = b"PCIR" + (0x1002).to_bytes(2, "little") + (0x66A1).to_bytes(2, "little")
    if part:
        rom[0x200:0x200 + len(part)] = part.encode()
    rom[0x300:0x300 + len(version)] = version.encode()
    return bytes(rom)


def config_space(rebar: bool | None) -> bytes:
    if rebar is None:
        return bytes(256)  # non-root: only the standard header is readable
    config = bytearray(4096)
    # AER (0x0001) at 0x100 -> next 0x200
    config[0x100:0x104] = (0x0001 | (1 << 16) | (0x200 << 20)).to_bytes(4, "little")
    if rebar:
        config[0x200:0x204] = (0x0015 | (1 << 16)).to_bytes(4, "little")
    else:
        config[0x200:0x204] = (0x000B | (1 << 16)).to_bytes(4, "little")
    return bytes(config)


def mkdev(root: Path, bdf: str, *, part: str | None, rebar: bool | None, resize: str | None = None,
          device: str = "0x66a1", vendor: str = "0x1002", valid: bool = True, bar0_start: int = 0) -> Path:
    dev = root / "bus/pci/devices" / bdf
    dev.mkdir(parents=True)
    (dev / "vendor").write_text(vendor + "\n")
    (dev / "device").write_text(device + "\n")
    (dev / "subsystem_vendor").write_text("0x1002\n")
    (dev / "subsystem_device").write_text("0x0834\n")
    end = bar0_start + 0x400000000 - 1
    (dev / "resource").write_text(f"0x{bar0_start:016x} 0x{end:016x} 0x000000000014220c\n")
    (dev / "config").write_bytes(config_space(rebar))
    (dev / "rom").write_bytes(synthetic_rom(part, valid=valid))
    if resize is not None:
        (dev / "resource0_resize").write_text(resize + "\n")
    return dev


# The real sysfs rom file is both the enable switch and the data. Record the
# enable/disable writes instead of letting them overwrite the fake ROM bytes.
calls: list[tuple[str, bool]] = []
vbios.enable_rom = lambda dev, enabled: calls.append((dev.name, enabled))

with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)

    # 1. The hardware report: fixed 16 GiB BAR0 VBIOS, no Resizable BAR.
    sysfs = base / "a/sys"
    mkdev(sysfs, "0000:03:00.0", part="113-D1631711-100", rebar=False)
    mkdev(sysfs, "0002:21:00.0", part=None, rebar=False, vendor="0x8086", device="0x272b")
    backups = base / "a/backup"
    result = vbios.identify(sysfs, backups)
    card = result["cards"][0] if result["cards"] else {}
    check("only the Vega 20 card is examined", len(result["cards"]) == 1 and card.get("bdf") == "0000:03:00.0", result["cards"])
    check("part number and version are read from the ROM",
          card.get("rom", {}).get("part_number") == "113-D1631711-100"
          and card["rom"].get("version") == "016.004.000.064.016969"
          and card["rom"].get("pcir_device") == "0x66a1", card.get("rom"))
    check("no Resizable BAR capability is detected", card.get("resizable_bar_capability") is False)
    check("BAR0 is reported unassigned", card.get("bar0", {}).get("state") == "unassigned")
    check("fixed-BAR VBIOS is a FAIL naming the reflash",
          any(c["status"] == "FAIL" and "reflash a VBIOS with Resizable BAR" in c["message"] for c in result["checks"]),
          result["checks"])
    check("ROM decoding is enabled for the read and disabled afterwards",
          calls == [("0000:03:00.0", True), ("0000:03:00.0", False)], calls)
    backup_path = Path(card.get("rom", {}).get("backup", "/nonexistent"))
    check("backup is written outside any report directory, mode 0600 in a 0700 directory",
          backup_path.is_file() and backup_path.parent == backups
          and stat.S_IMODE(backup_path.stat().st_mode) == 0o600
          and stat.S_IMODE(backups.stat().st_mode) == 0o700, backup_path)
    check("backup holds the exact ROM bytes",
          backup_path.is_file() and backup_path.read_bytes() == (sysfs / "bus/pci/devices/0000:03:00.0/rom").read_bytes())
    check("JSON result is serialisable", bool(json.dumps(result)))

    # 2. A Resizable BAR VBIOS whose ReBAR offers 256 MiB.
    sysfs = base / "b/sys"
    mkdev(sysfs, "0000:03:00.0", part="113-D1631700-111", rebar=True, resize="0000000000007f00")
    result = vbios.identify(sysfs, None)
    statuses = [c["status"] for c in result["checks"]]
    check("Resizable BAR VBIOS with 256 MiB passes without a backup",
          statuses == ["PASS", "PASS"] and "backup" not in result["cards"][0]["rom"], result["checks"])

    # 3. Documented ReBAR VBIOS but the capability is absent: contradiction is flagged.
    sysfs = base / "c/sys"
    mkdev(sysfs, "0000:03:00.0", part="113-D1640200-043", rebar=False)
    result = vbios.identify(sysfs, None)
    check("capability contradicting the documented VBIOS is a WARN",
          any(c["status"] == "WARN" and "documented with it" in c["message"] for c in result["checks"]), result["checks"])

    # 4. ReBAR present but 256 MiB not offered.
    sysfs = base / "d/sys"
    mkdev(sysfs, "0000:03:00.0", part="113-D163A1XT-045", rebar=True, resize="0000000000007e00")
    result = vbios.identify(sysfs, None)
    check("missing 256 MiB size is a FAIL",
          any(c["status"] == "FAIL" and "does not offer 256 MiB" in c["message"] for c in result["checks"]), result["checks"])

    # 5. Unknown part number, unreadable extended config space, invalid ROM.
    sysfs = base / "e/sys"
    mkdev(sysfs, "0000:03:00.0", part="113-D9999999-001", rebar=None)
    mkdev(sysfs, "0001:13:00.0", part="113-D1631700-111", rebar=True, valid=False)
    result = vbios.identify(sysfs, base / "e/backup")
    messages = " | ".join(c["message"] for c in result["checks"])
    check("unknown part number is a WARN", "113-D9999999-001 (version 016.004.000.064.016969) is not in docs" in messages, messages)
    check("unreadable extended config is a WARN, not a guess", "Resizable BAR capability unknown" in messages, messages)
    check("invalid ROM image is a FAIL and is not backed up",
          "no valid 0x55AA image" in messages and not any((base / "e/backup").glob("0001-13-00.0-*")), messages)

    # 6. Read errors are reported, not raised.
    def broken(dev: Path, enabled: bool) -> None:
        raise PermissionError("Permission denied")
    vbios.enable_rom = broken
    sysfs = base / "f/sys"
    mkdev(sysfs, "0000:03:00.0", part="113-D1631711-100", rebar=False)
    result = vbios.identify(sysfs, None)
    check("ROM read errors are a FAIL with the reason",
          any(c["status"] == "FAIL" and "Permission denied" in c["message"] for c in result["checks"]), result["checks"])

    # 7. No card.
    sysfs = base / "g/sys"
    (sysfs / "bus/pci/devices").mkdir(parents=True)
    check("no Vega 20 card yields an empty result", vbios.identify(sysfs, None)["cards"] == [])

print(f"failures={failures}")
raise SystemExit(1 if failures else 0)
