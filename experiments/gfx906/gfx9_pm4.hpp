#pragma once

#include <cstdint>

// Small, reviewed subset of the GFX9 PM4 packet encoding used by the
// gfx906 direct-dispatch experiment.  The second argument is the number of
// payload DWORDs (not the encoded count field).
namespace mi50::gfx906 {

constexpr uint32_t pm4_type3(uint32_t opcode, uint32_t payload_dwords) {
    return (3u << 30) |
           (((payload_dwords - 1u) & 0x3FFFu) << 16) |
           ((opcode & 0xFFu) << 8);
}

constexpr uint32_t PKT3_DISPATCH_DIRECT = 0x15;
constexpr uint32_t PKT3_ACQUIRE_MEM = 0x58;
constexpr uint32_t PKT3_SET_SH_REG = 0x76;

// COMPUTE_PGM_RSRC2.SCRATCH_EN: enable the wavefront private-segment scratch path.
constexpr uint32_t COMPUTE_PGM_RSRC2_SCRATCH_EN = 1u << 0;

// GFX9 CP_COHER_CNTL fields from gc_9_0_sh_mask.h.  Set both writeback and
// invalidation: TC_WB_ACTION_ENA is bit 18, TCL1_ACTION_ENA bit 22, and
// TC_ACTION_ENA bit 23.  The old (22 | 23) mask omitted the L2 writeback.
constexpr uint32_t ACQUIRE_MEM_TC_WB_ACTION_ENA = 1u << 18;
constexpr uint32_t ACQUIRE_MEM_TCL1_ACTION_ENA = 1u << 22;
constexpr uint32_t ACQUIRE_MEM_TC_ACTION_ENA = 1u << 23;
constexpr uint32_t ACQUIRE_MEM_CACHE_WRITEBACK_INVALIDATE =
    ACQUIRE_MEM_TC_WB_ACTION_ENA |
    ACQUIRE_MEM_TCL1_ACTION_ENA |
    ACQUIRE_MEM_TC_ACTION_ENA;

// SH register DWORD addresses (GC segment base 0x2000 + offsets from Linux
// gc_9_0_offset.h). SET_SH_REG takes them relative to SET_SH_REG_START.
constexpr uint32_t SET_SH_REG_START                 = 0x2C00;
constexpr uint32_t mmCOMPUTE_START_X                = 0x2E04; // X, Y, Z contiguous
constexpr uint32_t mmCOMPUTE_RESOURCE_LIMITS        = 0x2E15;
constexpr uint32_t mmCOMPUTE_STATIC_THREAD_MGMT_SE0 = 0x2E16; // SE0, SE1 contiguous
constexpr uint32_t mmCOMPUTE_STATIC_THREAD_MGMT_SE2 = 0x2E19; // SE2, SE3 (TMPRING_SIZE is 0x2E18)

// The kernel's amdgpu compute ring is shared by every process and SH registers
// are not reset between submissions, so a dispatch must not inherit another
// client's grid start offset, wave limits or CU masks. Values match the
// defaults Linux gfx_v9_0.c programs: START 0, RESOURCE_LIMITS 0, all CUs on.
constexpr uint32_t COMPUTE_DISPATCH_DEFAULTS_DWORDS = 5u + 5u + 4u;

inline uint32_t emit_compute_dispatch_defaults(uint32_t* ib, uint32_t idx) {
    ib[idx++] = pm4_type3(PKT3_SET_SH_REG, 4);
    ib[idx++] = mmCOMPUTE_START_X - SET_SH_REG_START;
    ib[idx++] = 0u; ib[idx++] = 0u; ib[idx++] = 0u;
    ib[idx++] = pm4_type3(PKT3_SET_SH_REG, 4);
    ib[idx++] = mmCOMPUTE_RESOURCE_LIMITS - SET_SH_REG_START;
    ib[idx++] = 0u; ib[idx++] = 0xFFFFFFFFu; ib[idx++] = 0xFFFFFFFFu;
    ib[idx++] = pm4_type3(PKT3_SET_SH_REG, 3);
    ib[idx++] = mmCOMPUTE_STATIC_THREAD_MGMT_SE2 - SET_SH_REG_START;
    ib[idx++] = 0xFFFFFFFFu; ib[idx++] = 0xFFFFFFFFu;
    return idx;
}

// Scratch (private segment) buffer descriptor, GFX9, matching ROCR 6.3.3
// AqlQueue::FillBufRsrcWord1/Word3: WORD1 SWIZZLE_ENABLE is bit 31 (bit 30 is
// CACHE_SWIZZLE); WORD3 = DST_SEL XYZW, NUM_FORMAT UINT, DATA_FORMAT 32,
// ELEMENT_SIZE 4 bytes, INDEX_STRIDE 64, ADD_TID_ENABLE.
constexpr uint32_t SCRATCH_SRD_WORD1_SWIZZLE_ENABLE = 1u << 31;
constexpr uint32_t scratch_srd_word3() {
    return (4u << 0) | (5u << 3) | (6u << 6) | (7u << 9) | // DST_SEL_X..W = SQ_SEL_X..W
           (4u << 12) |  // NUM_FORMAT  = BUF_NUM_FORMAT_UINT
           (4u << 15) |  // DATA_FORMAT = BUF_DATA_FORMAT_32
           (1u << 19) |  // ELEMENT_SIZE = 1 (4 bytes)
           (3u << 21) |  // INDEX_STRIDE = 3 (64 lanes)
           (1u << 23);   // ADD_TID_ENABLE
}
constexpr uint32_t SCRATCH_SRD_WORD3 = scratch_srd_word3();
static_assert(SCRATCH_SRD_WORD3 == 0x00EA4FACu, "ROCR 6.3.3 GFX9 scratch WORD3");

static_assert(((pm4_type3(PKT3_DISPATCH_DIRECT, 4) >> 16) & 0x3FFFu) == 3u,
              "DISPATCH_DIRECT has four payload DWORDs");
static_assert(((pm4_type3(PKT3_ACQUIRE_MEM, 6) >> 16) & 0x3FFFu) == 5u,
              "ACQUIRE_MEM has six payload DWORDs");
static_assert((ACQUIRE_MEM_CACHE_WRITEBACK_INVALIDATE & (1u << 18)) != 0,
              "ACQUIRE_MEM must request TC_WB_ACTION_ENA at bit 18");
static_assert(COMPUTE_PGM_RSRC2_SCRATCH_EN == 1u,
              "COMPUTE_PGM_RSRC2.SCRATCH_EN is bit 0");

} // namespace mi50::gfx906
