# Hardware test plan (Orange Pi 5 Plus + MI50)

Run these in order on the real board. Each phase depends on the previous one,
so stop at the first failure and send back the output named under **Send back**.
Nothing here has been run on hardware yet; the expected results come from the
source audit described in [TESTING.md](../TESTING.md).

Paths assume the repo is checked out at `~/mi50-arm`.

## Phase 0: Safety, before power-on

- A blower or ducted fan is on the MI50 (it is passive; it overheats within a
  minute of load).
- Separate ATX PSU, both 8-pin connectors, same power strip as the board.
- **Order:** switch the GPU PSU on first, then the board.

Watch the temperature during every later phase (millidegrees C):

```bash
watch -n2 'cat /sys/class/drm/card*/device/hwmon/hwmon*/temp*_input'
```

## Phase 1: The card is on the bus, and its BARs fit

```bash
lspci -nn -d 1002:
```

```bash
sudo ./scripts/check-mi50.sh 2>&1 | tee ~/mi50-phase1.txt
```

**Pass:** a `Vega 20 ... [1002:66a1]` line (66a0–66af also count), the
**upstream RK3588 link** at Gen3 x4, BAR0/BAR2/BAR5 allocated, and no
`[FAIL]` lines for PCI memory decoding or BAR assignment. Do not grade the
RK3588 uplink from an endpoint's own `LnkSta` if the card sits behind a
PCIe switch.

Before changing the PCI configuration, capture the read-only inventory:

```bash
GPU=$(lspci -D -nn -d 1002: | awk '/\\[1002:66a1\\]/ {print $1; exit}')
sudo lspci -D -s "$GPU" -vvv
sudo setpci -s "$GPU" COMMAND.w
sudo cat "/sys/bus/pci/devices/$GPU/resource"
for BAR in 0 2 5; do
  test ! -r "/sys/bus/pci/devices/$GPU/resource${BAR}_resize" ||
    sudo cat "/sys/bus/pci/devices/$GPU/resource${BAR}_resize"
done
sudo cat "/sys/bus/pci/devices/$GPU/vbios_version" 2>/dev/null || true
sudo dmesg | grep -iE 'ffffffff|BAR [0-5]|no space|failed to assign|PSP|VBIOS|xgpu|mailbox|AER'
```

`Control: Mem+` means memory decoding is enabled; `BusMaster-` only says
bus-master DMA is disabled and is not the same as `Mem-`. BAR5 is the AMDGPU
register-MMIO aperture, separate from the large VRAM BAR0. On Vega20,
`mmRCC_IOV_FUNC_IDENTIFIER` register index `0xDE5` is read during VF detection:
a read returning `0xffffffff` also sets bit 0 and can be misread as VF. Do not
treat MCBP enablement alone as proof of a real SR-IOV VF; `amdgpu_sriov_vf()`
forces MCBP on even when `amdgpu.mcbp=0`.

If BAR0 is unassigned, first inspect the resize mask and VBIOS ID; do not
rebuild the kernel before establishing whether the current BAR0 can be
resized. The current pinned RK3588 DTS describes a 1 GiB prefetchable outbound
range; its absolute silicon/ATU ceiling still needs TRM verification.

If BAR0 has a ReBAR mask with bit 3 set, 256 MiB is a supported size. Only
perform the unbind/resize/rebind operation below after confirming the mask and
accepting that it mutates the live PCI configuration. Otherwise, compare the
VBIOS ID to [HARDWARE.md](HARDWARE.md#vbios); preserve a read-only backup
before considering any flash.

If BAR0 is unassigned, try shrinking it to 256 MiB
([HARDWARE.md](HARDWARE.md#bar-space)). Replace the address with the one
`lspci -D` shows:

```bash
GPU=0004:41:00.0; cat /sys/bus/pci/devices/$GPU/resource0_resize
```

```bash
echo 8 | sudo tee /sys/bus/pci/devices/$GPU/resource0_resize
```

Also look at the root port's own BARs, which can eat the window
(arm-pcie-gpu-patches `0004` removes them):

```bash
sudo lspci -vv -s "$(basename "$(dirname "$(readlink -f /sys/bus/pci/devices/$GPU)")")" | grep -E 'Region|Memory behind'
```

**Send back:** `~/mi50-phase1.txt`.

## Phase 2: Kernel with the coherency fixes

Build Armbian with the extension, plus the established patchset (recommended)
and/or this repo's narrower patch ([KERNEL.md](KERNEL.md)). On the build host:

```bash
./scripts/fetch-arm-pcie-gpu-patches.sh 7.3 ~/build/userpatches/kernel/archive/rockchip64-7.3
```

```bash
./armbian/image/install-to-armbian-build.sh ~/build 7.3
```

```bash
cd ~/build && ./compile.sh kernel BOARD=orangepi5-plus BRANCH=edge ENABLE_EXTENSIONS=mi50-amdgpu
```

Boot it, then on the board:

```bash
grep -E 'CONFIG_(DRM_AMDGPU|HSA_AMD|DRM_FORCE_DMA_WRITE_COMBINED_MAPPINGS|ARM64_FORCE_PCIE_MMIO_DEVICE_MAPPINGS|ARM64_ALIGNMENT_FIXUPS)=' /boot/config-$(uname -r)
```

```bash
sudo dmesg | grep -iE 'amdgpu|kfd|AER|alignment|arm-smmu' | tee ~/mi50-phase2.txt
```

```bash
sudo ./scripts/check-mi50.sh 2>&1 | tee -a ~/mi50-phase2.txt
```

**Pass:** `[drm] Initialized amdgpu`, `kfd kfd: amdgpu: added device 1002:66a1`,
**no** `ring ... test failed` / `IB test failed`, `/dev/kfd` present, KFD node
`gfx_target_version=90006`. The three `ARM64_*`/`DRM_FORCE_*` options come from
arm-pcie-gpu-patches (names checked against its `linux/6.16` series); they are
absent if you used only this repo's patch.

**Key experiment, if Phase 2 fails or later phases give wrong numbers:** boot
the same kernel without the coherency patches and compare. Ring-test failures
that disappear with the patches confirm the diagnosis.

**Send back:** `~/mi50-phase2.txt`.

## Phase 3: Vulkan (no ROCm needed)

```bash
vulkaninfo --summary | grep -E 'deviceName|driverName|deviceType'
```

**Pass:** a `RADV VEGA20` / `AMD Instinct MI50` device of type
`PHYSICAL_DEVICE_TYPE_DISCRETE_GPU`.

```bash
./scripts/build-llamacpp.sh vulkan
```

```bash
LLAMA_BIN=~/llama.cpp/build-vulkan/bin ./scripts/gpu-parity.sh 2>&1 | tee ~/mi50-phase3.txt
```

**Pass:** no `FAIL` lines. Failures here, with a clean Phase 2, point at
coherency (wrong numbers rather than crashes).

A tiny model first, then a real one:

```bash
mkdir -p ~/models && curl -L -o ~/models/stories15M-q4_0.gguf https://huggingface.co/ggml-org/models/resolve/main/tinyllamas/stories15M-q4_0.gguf
```

```bash
~/llama.cpp/build-vulkan/bin/llama-completion -m ~/models/stories15M-q4_0.gguf -ngl 99 -n 48 -p "Once upon a time" --temp 0 -no-cnv
```

```bash
~/llama.cpp/build-vulkan/bin/llama-bench -m ~/models/YOUR-MODEL.gguf -ngl 99 -fa on | tee -a ~/mi50-phase3.txt
```

**Pass:** coherent text; `llama-bench` completes; nothing new in
`sudo dmesg | tail -30`.

**Send back:** `~/mi50-phase3.txt` and `sudo dmesg | tail -50`.

## Phase 4: ROCm

```bash
./scripts/build-rocm-aarch64.sh 2>&1 | tee ~/rocm-build.log
```

```bash
. ./scripts/rocm-env.sh && echo "HSA_USERPTR_FOR_PAGED_MEM=$HSA_USERPTR_FOR_PAGED_MEM"
```

```bash
rocminfo | grep -E 'Name:.*gfx906|Marketing'
```

```bash
hipcc --offload-arch=gfx906 tests/hip-smoke.hip -o /tmp/hip-smoke && /tmp/hip-smoke | tee ~/mi50-phase4.txt
```

**Pass:** `PASS: 1048576 values round-tripped through the GPU`. A `FAIL: h[...]`
line or a hang means coherency: retry with `HSA_DISABLE_CACHE=1`, then
`HSA_ENABLE_SDMA=0`, and note which one changed the result.

```bash
./scripts/build-llamacpp.sh hip
```

```bash
LLAMA_BIN=~/llama.cpp/build-hip/bin ./scripts/gpu-parity.sh 2>&1 | tee -a ~/mi50-phase4.txt
```

**Send back:** `~/mi50-phase4.txt`, and the last 100 lines of
`~/rocm-build.log` if the build failed.

## Phase 5: Math stack, PyTorch, bitsandbytes (optional, hours)

```bash
./scripts/build-rocm-math-and-torch.sh 2>&1 | tee ~/torch-build.log
```

**Pass:** `rocblas-bench` prints a GFLOPS line, and the script ends with
`PyTorch 2.5.1 ROCm gfx906 autograd check PASSED`.

```bash
./scripts/build-bitsandbytes-gfx906.sh 2>&1 | tee ~/bnb-build.log
```

**Pass:** `bitsandbytes 4-bit NF4 forward/backward PASSED on gfx906`.

**Send back:** the tail of whichever log failed.

## Phase 6: Experimental direct dispatch (optional)

Only after Phase 2 passes. It submits PM4 directly through `/dev/dri/renderD128`.

```bash
cmake -S experiments/gfx906 -B build/gfx906 -G Ninja -DCMAKE_BUILD_TYPE=Release && cmake --build build/gfx906
```

```bash
hipcc --offload-arch=gfx906 --genco --no-gpu-bundle-output tests/vec_add.hip -o build/gfx906/vec_add.hsaco
```

```bash
cd build/gfx906 && ./dispatch_gfx906 | tee ~/mi50-phase6.txt
```

**Pass:** `SUCCESS! All 1024 elements computed in VRAM on gfx906 via SDMA + PM4.`
The `Loaded vec_add.kd` line should show `kernarg_sgpr=USER_DATA_4..5`.

## Phase 7: Stability

```bash
for i in 1 2 3 4 5; do ~/llama.cpp/build-vulkan/bin/llama-bench -m ~/models/YOUR-MODEL.gguf -ngl 99 -r 5; done 2>&1 | tee ~/mi50-phase7.txt
```

```bash
sudo dmesg | grep -iE 'AER|amdgpu.*(timeout|reset|fault)' | tee -a ~/mi50-phase7.txt
```

**Pass:** steady numbers across runs, no AER errors, no GPU resets, temperature
stable. If it throttles, lower the cap (value in microwatts):

```bash
echo 150000000 | sudo tee /sys/class/drm/card*/device/hwmon/hwmon*/power1_cap
```

## Phase 8: Proxmox container (optional)

Follow [PROXMOX.md](PROXMOX.md), then inside the container:

```bash
ls -l /dev/kfd /dev/dri && /tmp/hip-smoke
```

**Pass:** the same `PASS` line as Phase 4.
