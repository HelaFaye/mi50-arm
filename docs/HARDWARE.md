# Hardware

## Link

- On the Orange Pi 5 Plus, the M.2 M-key slot is the RK3588 **PCIe 3.0 x4**
  controller (`pcie3x4`, `fe150000`). The link tops out at Gen3 x4, so the
  MI50 trains down to that.
- Use an M.2 to OCuLink (SFF-8611/8612) adapter and a short cable, 50 cm or
  less. A redriver on the adapter helps, but isn't magic. If
  `scripts/check-mi50.sh` shows the link below 8 GT/s, or `dmesg` shows AER
  errors, try a shorter or better cable first.
- Any OCuLink eGPU dock with an x16 slot and an ATX PSU input works.

## Power

- The MI50 is rated at 300 W through two 8-pin PCIe connectors. Use a quality
  ATX PSU of 550 W or more, and cables that aren't daisy-chained.
- **Order:** turn on the GPU's PSU first, then the board. The card must
  be up when the kernel probes the PCIe bus. If it isn't, do a power cycle; a
  bus rescan often won't recover it.
- Plug both supplies into the same power strip. **Don't** solder extra ground
  wires. The PCIe link already shares ground across many pins.
- To cut heat and power draw with only a small loss of inference speed, cap
  the board power once the stack works. The value is in microwatts; this
  example sets 150 W:
  `echo 150000000 | sudo tee /sys/class/drm/card*/device/hwmon/hwmon*/power1_cap`.
  (`rocm-smi` isn't part of the minimal ROCm build here.)

## Cooling

The MI50 is a **passively cooled** server card with no fan. Outside a server
chassis, it overheats and throttles or shuts down within a minute of load.
Mount a blower (a 3D-printed shroud with a 40 mm or 97 mm blower is common)
or a high-static-pressure fan ducted through the heatsink. Watch the
temperature:
`cat /sys/class/drm/card*/device/hwmon/hwmon*/temp*_input` (values are in millidegrees C).

## BAR space

**This is the most likely hard blocker.**

The `pcie3x4` controller's 64-bit prefetchable window is **1 GiB**
(`0x9_0000_0000`–`0x9_3fff_ffff` in `rk3588-extra.dtsi`), with about 14 MiB of
32-bit space. The RK3588 root port can also claim part of that window for
its own BARs; arm-pcie-gpu-patches `0004-PCI-dwrockchip-Disable-root-port-BARs`
exists because "root port BARs waste MMIO space, preventing large devices like
GPUs from assigning their BARs" ([KERNEL.md](KERNEL.md#existing-patchset-arm-pcie-gpu-patches)).
Check `lspci -vv -s <root port>` for `Region` lines if the GPU's BARs don't fit.
The MI50 needs:

| BAR | Purpose | Size |
| --- | --- | --- |
| BAR0 | VRAM aperture | 256 MiB, or the full VRAM (16 or 32 GiB) on large-BAR VBIOSes |
| BAR2 | Doorbells | 2 MiB |
| BAR5 | MMIO registers | 512 KiB |

If `check-mi50.sh` reports BAR0 as unassigned, or `dmesg` shows
`BAR 0: no space for [mem size 0x800000000 64bit pref]`, there are two
options, in this order:

1. **Resizable BAR.** If `lspci -vv` shows a `Physical Resizable BAR`
   capability, shrink BAR0 to 256 MiB before amdgpu binds:
   ```bash
   GPU=0000:01:00.0                                   # adjust to your bus ID
   cat /sys/bus/pci/devices/$GPU/resource0_resize     # bitmask; bit N = 2^N MiB supported
   echo $GPU | sudo tee /sys/bus/pci/drivers/amdgpu/unbind 2>/dev/null
   echo 8 | sudo tee /sys/bus/pci/devices/$GPU/resource0_resize   # 256 MiB
   echo $GPU | sudo tee /sys/bus/pci/drivers/amdgpu/bind
   ```
   To do this automatically at boot, put `amdgpu` on the module blacklist and
   run the commands above from a systemd unit, followed by `modprobe amdgpu`.
   amdgpu works fine with a small BAR: it uses a 256 MiB window for CPU access
   and the GPU still sees all 32 GB. amdgpu will try to grow the BAR back to
   full size, fail for lack of space, and keep 256 MiB, which is the intended
   outcome. It does *not* do the reverse: it won't shrink a large BAR on its
   own.
   If ACPI firmware asks the OS to preserve its PCI configuration (a `_DSM`
   function 5 returning 0), the kernel refuses every resize with `-ENOTSUPP`
   (`host->preserve_config` in `pci_resize_resource()`). edk2-rk3588's PCIe
   tables have no `_DSM`, so resizing works in both its ACPI mode and Device
   Tree mode. In **ACPI mode**, the 64-bit window is 768 MiB, and the largest
   single BAR is 512 MiB.
2. **A VBIOS with Resizable BAR.** If the card has no `Physical Resizable
   BAR` capability, option 1 is impossible, and the VBIOS is the only fix. See
   [VBIOS](#vbios) for which ones have it. Reflashing is risky. Use
   `amdvbflash` on an x86 machine, keep a backup of the original image, and
   match the memory size (16 GB vs 32 GB) exactly.

The 1 GiB figure above is the **current device-tree-described outbound
prefetchable range** in the pinned Linux 6.18.70 source. It is not, by itself,
proof of the RK3588 silicon's absolute outbound-window ceiling. Verify the
PCIe ATU/window limit against the RK3588 TRM before proposing a larger
device-tree range; do not assume a DTS edit can make a 16 GiB BAR routable.

## First-boot evidence before a kernel rebuild

Do not diagnose the BAR and SR-IOV observations independently. On Vega20,
AMDGPU reads `mmRCC_IOV_FUNC_IDENTIFIER` (register index `0xDE5`) through
its MMIO register aperture and classifies the device as a VF when bit 0 is
set. A nonresponsive MMIO read returning `0xffffffff` also has bit 0 set,
so a BAR/MMIO problem can produce a false-positive VF classification and
then force MCBP on. The source path is
[`amdgpu_virt_init_detect_asic()`](https://github.com/gregkh/linux/blob/faea3d7bf80f735e5d82e7aff9702cf9001fdb07/drivers/gpu/drm/amd/amdgpu/amdgpu_virt.c)
and
[`amdgpu_device_set_mcbp()`](https://github.com/gregkh/linux/blob/faea3d7bf80f735e5d82e7aff9702cf9001fdb07/drivers/gpu/drm/amd/amdgpu/amdgpu_device.c).
The latter unconditionally enables MCBP for a detected VF, overriding
`amdgpu.mcbp=0`; do not use that parameter as a workaround.

For the pinned Vega20 headers, `NBIO_BASE__INST0_SEG2` is `0x0D20` and
`mmRCC_IOV_FUNC_IDENTIFIER` is offset `0x00C5` with `BASE_IDX 2`. The
`RREG32_SOC15(NBIO, 0, ...)` access therefore resolves to dword register
index `0x0DE5`, which is byte offset `0x3794` within BAR5. The kernel patch
logs the value from the real driver `RREG32()` call; the userspace helper
reads only this single dword as a final, optional read-only probe.

Before another kernel build, capture these read-only facts on the board:

```bash
GPU=$(lspci -D -nn -d 1002: | awk '/\[1002:66a1\]/ {print $1; exit}')
sudo lspci -D -s "$GPU" -vvv
sudo setpci -s "$GPU" COMMAND.w
sudo cat "/sys/bus/pci/devices/$GPU/resource"
for BAR in 0 2 5; do
  FILE="/sys/bus/pci/devices/$GPU/resource${BAR}_resize"
  if [ -r "$FILE" ]; then
    printf 'BAR%s resize mask: ' "$BAR"
    sudo cat "$FILE"
  else
    printf 'BAR%s resize mask: unavailable\n' "$BAR"
  fi
done
sudo cat "/sys/bus/pci/devices/$GPU/vbios_version" 2>/dev/null || true
sudo dmesg | grep -iE 'ffffffff|BAR [0-5]|no space|failed to assign|PSP|VBIOS|ATOM|xgpu|mailbox|AER'
```

Interpret the fields separately:

- `Control: Mem+` means PCI memory decoding is enabled. `BusMaster-` means
  bus-master DMA is disabled; it is not equivalent to `Mem-` and does not
  alone prove CPU MMIO reads cannot reach BAR5.
- BAR0 is the VRAM aperture. BAR2 is a doorbell aperture. BAR5 is AMDGPU's
  register-MMIO window for these ASICs; the pinned driver maps BAR5 for
  register access. A mapped BAR5 does not prove its device registers are
  responding, so the raw `0xDE5` dword read is the decisive observation.
- If `resource0_resize` is absent and the VBIOS has no Resizable BAR
  capability, a fixed 16/32 GiB BAR0 cannot fit the current 1 GiB window.
  Linux encodes the capability mask with bit 0 = 1 MiB, bit 1 = 2 MiB, and
  so on: **bit 8 = 256 MiB**. The sysfs write value `8` is the separate size
  selector for 256 MiB; do not confuse that selector with capability bit 8.
  Read and decode the mask before any resize, and do not resize during the
  diagnostic bring-up phase.
- If `mmRCC_IOV_FUNC_IDENTIFIER=0xffffffff`, treat the VF classification as
  suspect until BAR5/device readiness is established. If the value is live
  and bit 0 is genuinely set, investigate the VBIOS/virtualization state next.

The diagnostic-only patch
[`0002-amdgpu-log-vega20-sriov-detection.patch`](../patches/0002-amdgpu-log-vega20-sriov-detection.patch)
adds the raw register value, all-ones indicator, PCI Command bits, and BAR0,
BAR2 and BAR5 start/end/flags to the same probe-stage log. It does not alter
VF detection or MCBP behavior. The diagnostic headless image preparation path
now stages this patch beside the non-coherent GTT patch and the kernel-stage
audit checks its exact hash, reverse-application and instrumented object build.
The image also installs `scripts/mi50-bringup-pci.py`; its collector saves the
PCI/VBIOS/kernel baseline before running GPU userspace checks and before the
optional isolated BAR5 probe. It never enables the PCI ROM sysfs file, writes
a BAR resize selector, or flashes a VBIOS.

## VBIOS

Whether option 1 above is possible depends on the VBIOS. `check-mi50.sh` reads
the version (`/sys/bus/pci/devices/<gpu>/vbios_version`, once amdgpu has bound)
and says which case applies. These are the MI50 32 GB VBIOSes in the community
comparison at
<https://gist.github.com/evilJazz/14a4c82a67f2c52a6bb5f9cea02f5e13>:

| VBIOS | Card | Resizable BAR | Full BAR0 | On RK3588 |
| --- | --- | --- | --- | --- |
| 113-D1631711-100 | AMD MI50 32 GB (2021) | **no** | 16 GiB | **can't work**: the BAR fits no window and can't be shrunk |
| 113-D1631700-111 | AMD MI50 32 GB (2020) | yes | 32 GiB | shrink BAR0 to 256 MiB (option 1) |
| 113-D1640200-043 | Radeon Pro V420 32 GB | yes | 32 GiB | shrink BAR0 to 256 MiB; display output, 178 W cap |
| 113-D163A1XT-045 | Apple Radeon Pro VII 32 GB | yes | 32 GiB | shrink BAR0 to 256 MiB; PCIe Gen 3 only (RK3588's maximum anyway) |

Limits of that comparison:

- It was done on x86, with AMD's original PCB. Some cards use a simplified PCB,
  with 240 TMUs and 60 ROPs instead of 256 and 64 (`amdgpu_top -d` shows which).
  The VBIOSes were not tested on it.
- With `113-D1631711-100`, even on x86, Vulkan sees only 16 GB of VRAM (HIP
  sees all 32).
- Cards with different VBIOS versions in one machine caused ROCm failures in
  that testing. Use one version across cards.

If amdgpu can't bind because the BAR doesn't fit, `vbios_version` isn't
available. Then check for the Resizable BAR capability with `lspci -vv`, or
read the VBIOS on an x86 machine with `amdvbflash -i`.

## Other aarch64 hosts

Hosts with coherent PCIe and large windows, such as Ampere Altra/AmpereOne and
NVIDIA Grace, avoid both the
coherency problem and the BAR problem. There, amdgpu works unmodified and
everything in this repo from Vulkan onward applies directly.
