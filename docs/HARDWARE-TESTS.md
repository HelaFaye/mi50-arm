# Hardware test plan (Orange Pi 5 Plus + MI50)

Run these phases in order on the real board. Each phase depends on the previous
one, so stop at the first failure. The Orange Pi 5 Plus has completed an initial
physical enumeration boot; the observed BAR allocation failure is recorded in
[TESTING.md](../TESTING.md). The AMDGPU initialization and runtime gates remain
open.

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

## Phase 1: Automatic PCIe, BAR, VBIOS and VF diagnostics

The initial physical boot established the PCIe path and exposed the primary
allocation failure:

- RK3588 root port to PCIe switch upstream: **Gen3 x4**.
- PCIe switch downstream to MI50: **Gen4 x16**. This is the internal switch
  hop, not the RK3588 host link.
- MI50 \`0000:03:00.0 [1002:66a1]\`: PCI memory decoding is enabled (\`Mem+\`),
  bus mastering is disabled (\`BusMaster-\`), and BAR5 is assigned at
  \`0xf0200000\` (512 KiB).
- BAR0 requests 16 GiB and BAR2 requests 2 MiB; both fail allocation in the
  current 1 GiB prefetchable window configured by the pinned RK3588 DTS.
- The boot then enters a recurring AMDGPU mailbox acknowledgement loop and
  does not reach the \`[drm] Initialized amdgpu\` completion marker or a
  registered KFD gfx906 topology node.

The endpoint's reported Gen4 x16 status is correct for its downstream switch
link. It must not be treated as evidence that the RK3588 uplink trained above
Gen3. The old endpoint-only warning was a false positive.

**The next boot is designed to collect the missing evidence automatically.**
The diagnostic headless image on
[\`fix/rk3588-mi50-firstboot-diagnostics\`](https://github.com/HelaFaye/mi50-arm/tree/fix/rk3588-mi50-firstboot-diagnostics)
stages the raw Vega20 VF/MCBP kernel diagnostic patch in Armbian's actual
Linux 6.18.70 patch directory. Its kernel audit verifies the patch SHA,
reverse-check and compilation of \`amdgpu_virt.o\` and \`amdgpu_device.o\`.

At boot, the enabled \`mi50-bringup-collect.service\` saves a report under
\`/var/log/mi50-bringup/<run-id>/\` and updates
\`/var/log/mi50-bringup/latest\`. The report automatically includes PCI
topology, root/upstream link state, PCI_COMMAND (Mem and BusMaster separately),
BAR0/BAR2/BAR5 start/end/flags, decoded Resizable BAR masks, VBIOS version and
any readable cached \`amdgpu_vbios\` blob, the kernel's raw VF register value,
all-ones/VF/IOV bits, the MCBP decision, KFD/AMDGPU completion and mailbox
state, Vulkan/ROCm probe results, and an optional BAR5 userspace read.

The register derivation is fixed to the pinned Vega20 headers:
\`0x0D20 + 0x00C5 = 0x0DE5\` (dword index), or byte offset \`0x3794\` in BAR5.
Linux's ReBAR capability mask uses bit 0 = 1 MiB, so **bit 8 = 256 MiB**.
The value written by the resize interface to select 256 MiB is \`8\`; that is
a size selector, not the capability bit number.

The collector publishes and syncs its safe PCI/kernel/VBIOS baseline before
running GPU userspace checks and before the final isolated BAR5 dword read.
That probe is restricted to the one VF-detection register. A timeout, signal
or MMIO access failure is recorded rather than retried. PCI ROM sysfs is never
enabled or read; no PCI config, BAR resize or VBIOS flash write is performed.

No interactive commands are required to trigger this phase. The next image
boot will create the report automatically. Retrieve the report directory or
\`latest\` and provide its summary and structured result for analysis. Do not
unbind/rebind AMDGPU, resize a BAR or flash a VBIOS before reviewing that
evidence. The 1 GiB DTS-described range is not proven to be the RK3588's
absolute silicon/ATU ceiling; TRM verification remains a separate task.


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
