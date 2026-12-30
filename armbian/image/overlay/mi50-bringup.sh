# RK3588 PCIe is non-coherent. Keep ROCm pageable host memory on kernel GTT.
export HSA_USERPTR_FOR_PAGED_MEM=0
unset HSA_OVERRIDE_GFX_VERSION
# OpenCL: Rusticl exposes no driver unless enabled. Enable radeonsi (the MI50)
# only, so the board's Mali GPU is not offered as an OpenCL device.
export RUSTICL_ENABLE=radeonsi
