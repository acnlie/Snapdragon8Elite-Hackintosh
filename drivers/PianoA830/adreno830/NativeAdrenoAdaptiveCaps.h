// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef NATIVE_ADRENO_ADAPTIVE_CAPS_H
#define NATIVE_ADRENO_ADAPTIVE_CAPS_H

#include <stdint.h>

// Runtime adaptive GPU memory caps scaled from XNU max_mem (8 / 12 / 16 / 24 GiB).
// Pure freestanding C++17 header: compiles identically in PianoA830.cpp (kernel)
// and host unit tests (tests/test_adaptive_caps.cpp).
//
// Anchored to the verified 24 GiB adopted profile (~22 GiB max_mem):
//   paged_cap_mib        = 33% of RAM, clamped [1792, 7168] MiB  (24G -> 7168)
//   ws_reserve_mib       =  7% of RAM, clamped [ 512, 1536] MiB  (24G -> 1536)
//   proc_cap_mib         = 26% of RAM, clamped [1024, 5632] MiB,
//                          and <= paged_cap_mib - ws_reserve_mib (24G -> 5632)
//   alloc_cap_mib        = 28% of RAM, clamped [1280, 6144] MiB  (24G -> 6144)
//   global_alloc_cap_mib = 38% of RAM, clamped [1792, 8192] MiB,
//                          and >= alloc_cap_mib                  (24G -> 8192)
struct NativeAdrenoAdaptiveCaps {
    uint32_t paged_cap_mib;
    uint32_t ws_reserve_mib;
    uint32_t proc_cap_mib;
    uint32_t alloc_cap_mib;
    uint32_t global_alloc_cap_mib;
};

struct NativeAdrenoCapOverrides {
    bool has_paged_cap = false;
    uint32_t paged_cap_mib = 0;
    bool has_ws_reserve = false;
    uint32_t ws_reserve_mib = 0;
    bool has_proc_cap = false;
    uint32_t proc_cap_mib = 0;
    bool has_alloc_cap = false;
    uint32_t alloc_cap_mib = 0;
    bool has_global_alloc_cap = false;
    uint32_t global_alloc_cap_mib = 0;
    bool fixed_legacy_24g = false;   // piano-gpu-mem-caps=fixed
};

static inline constexpr uint32_t nativeAdrenoClampU32(uint64_t v, uint32_t lo, uint32_t hi)
{
    if (v < lo) return lo;
    if (v > hi) return hi;
    return static_cast<uint32_t>(v);
}

static inline constexpr NativeAdrenoAdaptiveCaps nativeAdrenoDeriveAdaptiveCaps(uint64_t ram_bytes)
{
    const uint64_t mib = ram_bytes >> 20;
    const uint32_t paged = nativeAdrenoClampU32((mib * 33u) / 100u, 1792u, 7168u);
    const uint32_t ws_res = nativeAdrenoClampU32((mib * 7u) / 100u, 512u, 1536u);
    const uint32_t non_ws = paged > ws_res ? (paged - ws_res) : 1024u;
    uint32_t proc = nativeAdrenoClampU32((mib * 26u) / 100u, 1024u, 5632u);
    if (proc > non_ws) proc = non_ws;
    const uint32_t alloc = nativeAdrenoClampU32((mib * 28u) / 100u, 1280u, 6144u);
    uint32_t galloc = nativeAdrenoClampU32((mib * 38u) / 100u, 1792u, 8192u);
    if (galloc < alloc) galloc = alloc;
    return {paged, ws_res, proc, alloc, galloc};
}

static inline constexpr NativeAdrenoAdaptiveCaps
nativeAdrenoResolveAdaptiveCaps(uint64_t ram_bytes, const NativeAdrenoCapOverrides &ov)
{
    if (ov.fixed_legacy_24g) {
        return {
            ov.has_paged_cap ? ov.paged_cap_mib : 0u,              // 0 -> NativeAdrenoVmPagedCapDefault (7168)
            ov.has_ws_reserve ? ov.ws_reserve_mib : 0u,            // 0 -> NativeAdrenoVmPagedReserveDefault (1536)
            ov.has_proc_cap ? ov.proc_cap_mib : 0u,                // 0 -> NativeAdrenoProcCapDefault (2048)
            ov.has_alloc_cap ? ov.alloc_cap_mib : 6144u,           // 0 = off; default 6144
            ov.has_global_alloc_cap ? ov.global_alloc_cap_mib : 0u // 0 -> NativeAdrenoGlobalAllocCapDefault (8192)
        };
    }

    const NativeAdrenoAdaptiveCaps derived = nativeAdrenoDeriveAdaptiveCaps(ram_bytes);
    const uint32_t paged = (ov.has_paged_cap && ov.paged_cap_mib != 0) ? ov.paged_cap_mib : derived.paged_cap_mib;
    uint32_t ws_res = (ov.has_ws_reserve && ov.ws_reserve_mib != 0) ? ov.ws_reserve_mib : derived.ws_reserve_mib;
    if (ws_res >= paged) ws_res = paged / 4u;

    uint32_t proc = derived.proc_cap_mib;
    if (ov.has_proc_cap && ov.proc_cap_mib != 0) {
        proc = ov.proc_cap_mib;
        // When the shared 24 GiB profile passes piano-gpu-mem-proc-cap-mib=5632
        // without overriding paged_cap, clamp to paged - ws_reserve so 8/12/16 GiB
        // boards enforce per-process isolation before hitting the global cap.
        if (!ov.has_paged_cap && proc > paged - ws_res) {
            proc = paged - ws_res;
        }
    } else if (proc > paged - ws_res) {
        proc = paged - ws_res;
    }

    // Explicit piano-gpu-mem-alloc-cap-mib=0 preserves the documented "0 = off" switch.
    const uint32_t alloc = ov.has_alloc_cap ? ov.alloc_cap_mib : derived.alloc_cap_mib;
    uint32_t galloc = (ov.has_global_alloc_cap && ov.global_alloc_cap_mib != 0)
        ? ov.global_alloc_cap_mib
        : derived.global_alloc_cap_mib;
    if (alloc != 0 && galloc < alloc) galloc = alloc;

    return {paged, ws_res, proc, alloc, galloc};
}

#endif
