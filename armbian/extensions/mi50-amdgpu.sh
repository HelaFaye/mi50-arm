# Armbian build extension: enable amdgpu + KFD (ROCm) for an MI50 on rockchip64.
#
# Install (from your armbian/build checkout):
#   mkdir -p userpatches/extensions
#   cp /path/to/mi50-arm/armbian/extensions/mi50-amdgpu.sh userpatches/extensions/
#   # the coherency patch goes in the family's patch dir for your kernel version,
#   # e.g. edge = 7.3, current = 6.18 (see config/sources/families/include/rockchip64_common.inc):
#   mkdir -p userpatches/kernel/archive/rockchip64-7.3
#   cp /path/to/mi50-arm/patches/0001-*.patch userpatches/kernel/archive/rockchip64-7.3/
#   ./compile.sh kernel BOARD=orangepi5-plus BRANCH=edge ENABLE_EXTENSIONS=mi50-amdgpu
#
# Stock Armbian rockchip64 kernels do not build amdgpu at all, so this is required.

function custom_kernel_config__mi50_amdgpu() {
	opts_m+=("DRM_AMDGPU")
	opts_y+=("DRM_AMDGPU_USERPTR" "HSA_AMD")
	# Optional HMM-based SVM (HIP managed memory). Armbian leaves memory hotplug off,
	# so its ZONE_DEVICE/DEVICE_PRIVATE dependencies must be enabled explicitly.
	opts_y+=("MEMORY_HOTPLUG" "MEMORY_HOTREMOVE" "ZONE_DEVICE" "DEVICE_PRIVATE" "HSA_AMD_SVM")
	# Not needed for compute; keeps the module smaller.
	opts_n+=("DRM_AMDGPU_SI" "DRM_AMDGPU_CIK")
}

function extension_prepare_config__mi50_amdgpu_firmware() {
	# amdgpu needs amdgpu/vega20_*.bin at probe time.
	display_alert "mi50-amdgpu" "full firmware package for vega20 blobs" "info"
	declare -g BOARD_FIRMWARE_INSTALL="-full"
}

# Armbian calls kernel_post_patching after every kernel patch series has been
# applied and before kernel configuration/build. Invalidate each translation
# unit changed by the MI50 patches so an incremental object cache cannot reuse
# pre-patch objects. Touching source mtimes leaves source contents and cache
# artifacts intact; Kbuild then recompiles the corresponding .o files.
function kernel_post_patching__mi50_amdgpu_rebuild_noncoherent_ttm() {
	[[ "${PATCH_ONLY:-no}" != "yes" && "${CREATE_PATCHES:-no}" != "yes" ]] || return 0

	[[ -n "${kernel_work_dir:-}" ]] \
		|| exit_with_error "mi50-amdgpu: kernel work directory is unset"
	declare amdgpu_dir="${kernel_work_dir}/drivers/gpu/drm/amd/amdgpu"
	declare ttm_source="${amdgpu_dir}/amdgpu_ttm.c"
	declare virt_source="${amdgpu_dir}/amdgpu_virt.c"
	declare device_source="${amdgpu_dir}/amdgpu_device.c"

	[[ -f "${ttm_source}" ]] \
		|| exit_with_error "mi50-amdgpu: patched TTM source is missing" "${ttm_source}"
	grep -Fq "if (caching == ttm_cached && !dev_is_dma_coherent(adev->dev))" "${ttm_source}" \
		|| exit_with_error "mi50-amdgpu: non-coherent GTT patch is absent after kernel patching" "${ttm_source}"

	[[ -f "${virt_source}" ]] \
		|| exit_with_error "mi50-amdgpu: patched Vega20 virtualization source is missing" "${virt_source}"
	grep -Fq "SR-IOV diagnostic: mmRCC_IOV_FUNC_IDENTIFIER[0xDE5]" "${virt_source}" \
		|| exit_with_error "mi50-amdgpu: Vega20 VF diagnostic patch is absent after kernel patching" "${virt_source}"

	[[ -f "${device_source}" ]] \
		|| exit_with_error "mi50-amdgpu: patched Vega20 device source is missing" "${device_source}"
	grep -Fq "MCBP diagnostic: parameter=%d detected_vf=%u enabled=%u" "${device_source}" \
		|| exit_with_error "mi50-amdgpu: Vega20 MCBP diagnostic patch is absent after kernel patching" "${device_source}"

	touch -- "${ttm_source}" "${virt_source}" "${device_source}"
	display_alert "mi50-amdgpu" "invalidated cached AMDGPU TTM, virtualization and device objects after MI50 patching" "info"
}
