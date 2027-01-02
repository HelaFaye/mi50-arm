# Hardware test plan (Orange Pi 5 Plus + MI50)

Run these in order on the real board. Each phase depends on the previous one,
so stop at the first failure and send back the output named under **Send back**.
Nothing here has been run on hardware yet; the expected results come from the
source audit described in [TESTING.md](../TESTING.md).

Paths assume the repo is checked out at `~/mi50-arm`.

## Optional host-side GPU preflight (Ryzen 7 7730U; separate from board phases)

This optional track uses the Ryzen 7 7730U's integrated Radeon GPU on the
Linux development host to exercise the generic Mesa RADV/Vulkan compute path.
It can catch llama.cpp Vulkan integration and GPU-vs-CPU numerical issues
before the physical MI50 is available. It is **not** an Orange Pi phase and
does not qualify or emulate an MI50.

On Arch Linux, install the host build and Vulkan tools/drivers:

```bash
sudo pacman -S --needed base-devel cmake ninja git pkgconf curl pciutils mesa vulkan-radeon vulkan-tools shaderc spirv-headers vulkan-headers
```

Confirm that the Radeon iGPU is bound to `amdgpu` and that Vulkan exposes the
hardware through RADV (not only a software renderer such as lavapipe):

```bash
lspci -nnk | grep -A3 -E 'VGA|Display|3D'
```

```bash
ls -l /dev/dri
```

```bash
vulkaninfo --summary | grep -E 'deviceName|driverName|deviceType'
```

**Pass:** the Ryzen system's Radeon device appears as a Vulkan physical device
using `RADV`. Record the complete `vulkaninfo --summary` output so the
device and driver are unambiguous.

Run the host preflight from the active desktop user's session:

```bash
./scripts/test-host-radv.sh
```

This inventory-only invocation writes a report under
`$XDG_STATE_HOME/mi50-host-radv/` (or `~/.local/state/mi50-host-radv/`).
It identifies the integrated AMD physical Vulkan device using Mesa RADV,
records the host kernel, CPU/display inventory, DRM nodes, Vulkan summary and
Wayland session presence, and fails closed when the target is ambiguous. It
refuses to run as root. The default report mode does not need to build software.

After installing the packages above, build llama.cpp in the helper's separate
default checkout and run the parity suite against only the selected Radeon:

```bash
./scripts/test-host-radv.sh --build --parity
```

The helper uses `~/mi50-radv-llama.cpp` by default, preserving an existing
`~/llama.cpp` checkout. To reuse an already-built tree, set `LLAMA_DIR` or
`LLAMA_BIN` and run `--parity`. The helper uses llama.cpp's
`GGML_VK_VISIBLE_DEVICES` selection before listing devices and running
`gpu-parity.sh -b Vulkan0`, so the parity result is tied to the integrated
RADV device it discovered rather than another Vulkan adapter. The selected
Vulkan physical-device index is recorded in the report.

The helper does not bind VFIO, change DRM device permissions, restart KWin,
modify the active Wayland session, or adjust GPU power settings. Plasma should
continue rendering through the shared host driver; heavy Vulkan parity work
can still contend for GPU time and cause animation or interaction stutter.
This is shared-device use, not exclusive assignment.

QEMU's optional VirGL/Venus capability inventory is separate:

```bash
./scripts/test-host-radv.sh --qemu-probe
```

This checks whether the installed QEMU advertises `virtio-gpu-gl` and a
`venus` property, and records host Vulkan extension / virglrenderer metadata.
It does **not** boot a guest or prove guest OpenGL/Vulkan runtime operation.
QEMU documents VirGL GL translation and Venus Vulkan translation; Venus needs
host blob support, virglrenderer 1.0.0 or newer, and a Linux 6.13+ host kernel.
Mesa additionally requires host Vulkan 1.1 and
`VK_KHR_external_memory_fd`, and explicitly notes that not every nominally
compatible driver is expected to work. A guest needs `CONFIG_DRM_VIRTIO_GPU`;
verify its kernel and Mesa versions separately. Only use accelerated 3D with
trusted guests because guest access to this path gives broad access to the
host GPU. See the [QEMU VirtIO-GPU documentation](https://www.qemu.org/docs/master/system/devices/virtio/virtio-gpu.html)
and [Mesa Venus requirements](https://docs.mesa3d.org/drivers/venus.html).

AMD lists the Ryzen 7 7730U graphics as Radeon Graphics with 8 graphics cores
and a 2 GHz graphics frequency; this identifies the class of integrated GPU,
not gfx906 compatibility or performance equivalence. See
[AMD's Ryzen 7 7730U specifications](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-7-7730u.html).
llama.cpp's current Vulkan backend implements the
`GGML_VK_VISIBLE_DEVICES` device-index filter in
[ggml-vulkan.cpp](https://github.com/ggml-org/llama.cpp/blob/master/ggml/src/ggml-vulkan/ggml-vulkan.cpp#L7234-L7252).

**Evidence boundary:** this host test validates generic Vulkan/llama.cpp
behavior on the 7730U's integrated Radeon only. It does not validate gfx906
code execution, MI50-specific Vulkan/HIP kernels, ROCm/KFD, MI50 VRAM, PCIe BAR
allocation, RK3588 PCIe coherency/DMA, or the Orange Pi boot path. Do not use
it to mark any MI50 hardware or release-readiness gate as passed. Keep the
physical board phases below as the authoritative target-hardware qualification.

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

**Pass:** a `Vega 20 ... [1002:66a1]` line (66a0–66af also count), link
`8GT/s`, and no `[FAIL] BAR0 ... is NOT assigned`.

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

**OpenCL (Rusticl, no ROCm either):**

```bash
RUSTICL_ENABLE=radeonsi clinfo --list
```

**Pass:** a `rusticl` platform listing a radeonsi / `vega20` device. The
bring-up image sets `RUSTICL_ENABLE=radeonsi` in its login profile, and its
collector saves this output as `17-opencl.txt`. Enabling radeonsi only keeps
the board's Mali GPU out of the OpenCL device list.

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
