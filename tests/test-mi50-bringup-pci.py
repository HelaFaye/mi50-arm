#!/usr/bin/env python3
"""Synthetic tests for read-only MI50 PCI/ReBAR/VBIOS and BAR5 diagnostics."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import struct
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODULE_PATH = ROOT / "scripts/mi50-bringup-pci.py"
SPEC = importlib.util.spec_from_file_location("mi50_bringup_pci", MODULE_PATH)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("could not import mi50-bringup-pci.py")
PCI = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PCI)

BDF = "0000:03:00.0"
MEMORY_FLAGS = 0x000000000014220C
BAR5_FLAGS = 0x0000000000040200


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def option_rom_fixture() -> bytes:
    data = bytearray(512)
    data[0:2] = b"\x55\xaa"
    struct.pack_into("<H", data, 0x18, 0x40)
    data[0x40:0x44] = b"PCIR"
    struct.pack_into("<HH", data, 0x44, 0x1002, 0x66A1)
    struct.pack_into("<H", data, 0x50, 1)
    data[0x54] = 0
    data[0x55] = 0x80
    data[0x100:0x100 + len(b"113-D1631711-100")] = b"113-D1631711-100"
    return bytes(data)


def make_device(root: Path) -> tuple[Path, Path]:
    device = root / "sys/bus/pci/devices" / BDF
    device.mkdir(parents=True)
    (device / "vendor").write_text("0x1002\n", encoding="ascii")
    (device / "device").write_text("0x66a1\n", encoding="ascii")
    config = bytearray(256)
    struct.pack_into("<H", config, 4, 0x0002)  # Mem+, BusMaster-
    (device / "config").write_bytes(config)

    rows = []
    for _ in range(17):
        rows.append((0, 0, 0))
    rows[0] = (0x900000000, 0x93FFFFFFF, MEMORY_FLAGS)
    rows[2] = (0x910000000, 0x9101FFFFF, MEMORY_FLAGS)
    rows[5] = (0xF0200000, 0xF027FFFF, BAR5_FLAGS)
    with (device / "resource").open("w", encoding="ascii") as stream:
        for start, end, flags in rows:
            stream.write(f"0x{start:016x} 0x{end:016x} 0x{flags:016x}\n")

    # Linux formats resourceN_resize as hexadecimal without a 0x prefix.
    (device / "resource0_resize").write_text("0000000000000100\n", encoding="ascii")
    (device / "resource2_resize").write_text("0000000000000008\n", encoding="ascii")
    (device / "vbios_version").write_text("113-D1631711-100\n", encoding="ascii")
    # Presence/metadata only. The helper must never read this file.
    (device / "rom").write_bytes(b"PCI ROM sysfs must not be read or enabled")

    resource5 = device / "resource5"
    with resource5.open("wb") as stream:
        stream.truncate(0x80000)
    debugfs = root / "sys/kernel/debug/dri/0"
    debugfs.mkdir(parents=True)
    (debugfs / "amdgpu_vbios").write_bytes(option_rom_fixture())
    return device, resource5


def test_resize_mask() -> None:
    mask = PCI.parse_resize_mask("0000000000000100")
    require(mask["available"], "unprefixed sysfs resize mask must parse")
    require(mask["mask"] == 0x100, "resize mask must parse as hexadecimal")
    require(mask["supports_256mib"], "bit 8 must denote 256MiB")
    require(mask["sizes"] == [{"bit": 8, "mib": 256, "bytes": 256 * 1024 * 1024}],
            "bit 8 size decoding is incorrect")
    require(mask["size_selector_for_256mib"] == 8,
            "256MiB write selector must remain 8")
    old_wrong_bit = PCI.parse_resize_mask("0000000000000008")
    require(not old_wrong_bit["supports_256mib"],
            "bit 3 is 8MiB, not 256MiB")


def test_snapshot_and_cached_vbios() -> tuple[Path, Path]:
    with tempfile.TemporaryDirectory(prefix="mi50-pci-snapshot-") as tmp:
        root = Path(tmp) / "root"
        root.mkdir()
        device, resource5 = make_device(root)
        output = Path(tmp) / "report"
        before_resize = (device / "resource0_resize").read_bytes()
        before_rom = (device / "rom").read_bytes()

        result = PCI.collect_snapshot(BDF, root, output)
        require(result["pci_command"]["available"], "PCI_COMMAND config read missing")
        require(result["pci_command"]["memory_enabled"], "PCI Mem+ not decoded")
        require(not result["pci_command"]["bus_master_enabled"],
                "BusMaster- must remain distinct from Mem+")
        require(result["bars"]["BAR0"]["assigned"], "BAR0 allocation not captured")
        require(result["bars"]["BAR2"]["size_bytes"] == 2 * 1024 * 1024,
                "BAR2 size must be 2MiB")
        require(result["bars"]["BAR5"]["size_bytes"] == 512 * 1024,
                "BAR5 size must be 512KiB")
        require(result["resizable_bar"]["resource0_resize"]["supports_256mib"],
                "BAR0 ReBAR 256MiB support was not detected")
        require(result["resizable_bar"]["resource2_resize"]["sizes"][0]["mib"] == 8,
                "BAR2 mask bit 3 should decode as 8MiB")
        require(result["vbios_version"] == "113-D1631711-100",
                "VBIOS version sysfs metadata missing")
        require(result["pci_rom_sysfs"]["present"], "PCI ROM sysfs presence not captured")
        require(result["pci_rom_sysfs"]["read"] is False,
                "PCI ROM sysfs must be metadata-only")
        cached = result["amdgpu_vbios_debugfs"]["cached_roms"]
        require(len(cached) == 1 and cached[0]["status"] == "saved read-only cached VBIOS",
                "cached amdgpu_vbios blob was not saved")
        rom = cached[0]["rom"]
        require(rom["pcir"]["vendor_id"] == "0x1002", "cached VBIOS PCIR vendor mismatch")
        require(rom["pcir"]["device_id"] == "0x66a1", "cached VBIOS PCIR device mismatch")
        require("113-D1631711-100" in rom["board_part_numbers"],
                "cached VBIOS board-part number not extracted")
        saved = output / cached[0]["report_file"]
        require(saved.read_bytes() == option_rom_fixture(), "cached ROM artifact differs from source")
        require((device / "resource0_resize").read_bytes() == before_resize,
                "snapshot must not write the ReBAR resize attribute")
        require((device / "rom").read_bytes() == before_rom,
                "snapshot must not modify PCI ROM attribute")
        require((output / "16-pci-vbios.json").is_file(),
                "structured PCI/VBIOS snapshot file missing")
        return root, resource5


def test_bar5_probe(root: Path, resource5: Path) -> None:
    with resource5.open("r+b") as stream:
        stream.seek(PCI.VF_REGISTER_BAR5_OFFSET)
        stream.write(struct.pack("<I", 0x00001234))
    live = PCI.isolated_bar5_probe(BDF, root, timeout=4)
    require(live["status"] == "read", f"isolated BAR5 read failed: {live}")
    require(live["value"] == "0x00001234", "BAR5 dword offset returned wrong value")
    require(live["dword_register_index"] == "0x0de5", "Vega20 dword register index mismatch")
    require(live["bar5_byte_offset"] == "0x3794", "Vega20 BAR5 byte offset mismatch")
    require(not live["vf_bit"] and not live["all_ones"],
            "live VF-clear register was misclassified")

    with resource5.open("r+b") as stream:
        stream.seek(PCI.VF_REGISTER_BAR5_OFFSET)
        stream.write(struct.pack("<I", 0xFFFFFFFF))
    all_ones = PCI.isolated_bar5_probe(BDF, root, timeout=4)
    require(all_ones["status"] == "read", f"all-ones BAR5 read failed: {all_ones}")
    require(all_ones["all_ones"] and all_ones["vf_bit"] and all_ones["iov_bit"],
            "all-ones BAR5 register value must set all derived bits")

    device = root / "sys/bus/pci/devices" / BDF
    config = bytearray((device / "config").read_bytes())
    struct.pack_into("<H", config, 4, 0x0004)  # BusMaster+ but Mem-
    (device / "config").write_bytes(config)
    skipped = PCI.isolated_bar5_probe(BDF, root, timeout=4)
    require(skipped["status"] == "skipped",
            "BAR5 probe must skip when PCI memory decoding is disabled")


def main() -> None:
    test_resize_mask()
    root, resource5 = test_snapshot_and_cached_vbios()
    test_bar5_probe(root, resource5)
    print("PASS: ReBAR mask uses bit 8 for 256MiB, not bit 3")
    print("PASS: PCI_COMMAND Mem and BusMaster bits are decoded independently")
    print("PASS: BAR0/BAR2/BAR5, VBIOS version and cached ROM metadata captured")
    print("PASS: PCI ROM sysfs is metadata-only and no ReBAR/ROM write occurs")
    print("PASS: isolated BAR5 read resolves Vega20 register 0x0DE5 at byte offset 0x3794")
    print("PASS: all-ones and VF/IOV bit interpretation")
    print("7 diagnostic helper assertions passed")


if __name__ == "__main__":
    main()
