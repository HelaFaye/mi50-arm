#include "../experiments/gfx906/gfx9_pm4.hpp"

#include <cstdint>

using mi50::gfx906::pm4_type3;

constexpr uint32_t count_field(uint32_t header) {
    return (header >> 16) & 0x3FFFu;
}

static_assert(count_field(pm4_type3(mi50::gfx906::PKT3_DISPATCH_DIRECT, 4)) == 3,
              "DISPATCH_DIRECT count must encode four payload DWORDs");
static_assert(count_field(pm4_type3(mi50::gfx906::PKT3_ACQUIRE_MEM, 6)) == 5,
              "ACQUIRE_MEM count must encode six payload DWORDs");
static_assert(count_field(pm4_type3(mi50::gfx906::PKT3_SET_SH_REG, 3)) == 2,
              "SET_SH_REG with one register and two values is three payload DWORDs");
static_assert((mi50::gfx906::ACQUIRE_MEM_CACHE_WRITEBACK_INVALIDATE & (1u << 18)) != 0,
              "must include TC_WB_ACTION_ENA");
static_assert((mi50::gfx906::ACQUIRE_MEM_CACHE_WRITEBACK_INVALIDATE & (1u << 22)) != 0,
              "must include TCL1_ACTION_ENA");
static_assert((mi50::gfx906::ACQUIRE_MEM_CACHE_WRITEBACK_INVALIDATE & (1u << 23)) != 0,
              "must include TC_ACTION_ENA");
static_assert(mi50::gfx906::COMPUTE_PGM_RSRC2_SCRATCH_EN == 1u,
              "GFX9 scratch enable is COMPUTE_PGM_RSRC2 bit 0");

static_assert(mi50::gfx906::SCRATCH_SRD_WORD1_SWIZZLE_ENABLE == (1u << 31),
              "GFX9 SQ_BUF_RSRC_WORD1.SWIZZLE_ENABLE is bit 31; bit 30 is CACHE_SWIZZLE");
static_assert((mi50::gfx906::SCRATCH_SRD_WORD3 >> 23 & 1u) == 1u,
              "scratch descriptor must set ADD_TID_ENABLE");

#include <cstdio>

int main() {
    using namespace mi50::gfx906;
    uint32_t ib[64] = {};
    const uint32_t n = emit_compute_dispatch_defaults(ib, 0);
    const uint32_t expected[] = {
        pm4_type3(PKT3_SET_SH_REG, 4), 0x204u, 0u, 0u, 0u,                    // COMPUTE_START_X..Z
        pm4_type3(PKT3_SET_SH_REG, 4), 0x215u, 0u, 0xFFFFFFFFu, 0xFFFFFFFFu,  // RESOURCE_LIMITS, SE0, SE1
        pm4_type3(PKT3_SET_SH_REG, 3), 0x219u, 0xFFFFFFFFu, 0xFFFFFFFFu,      // SE2, SE3
    };
    bool ok = n == COMPUTE_DISPATCH_DEFAULTS_DWORDS &&
              n == sizeof(expected) / sizeof(expected[0]);
    for (uint32_t i = 0; ok && i < n; ++i) ok = ib[i] == expected[i];
    std::printf("%s: compute dispatch defaults emit %u DWORDs at the GFX9 SH offsets\n",
                ok ? "PASS" : "FAIL", n);
    return ok ? 0 : 1;
}
