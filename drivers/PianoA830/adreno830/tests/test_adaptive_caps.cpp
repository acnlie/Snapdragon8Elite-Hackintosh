// SPDX-License-Identifier: BSD-2-Clause-Patent
// host-test:
#include "../NativeAdrenoAdaptiveCaps.h"
#include <cassert>
#include <cstdio>

static constexpr uint64_t MiB = 1ull << 20;
static constexpr uint64_t GiB = 1ull << 30;

int main()
{
    // 1. Verified 24 GiB adopted (~22 GiB max_mem) matches exact upstream constants.
    {
        const auto c = nativeAdrenoDeriveAdaptiveCaps(22ull * GiB);
        assert(c.paged_cap_mib == 7168u);
        assert(c.ws_reserve_mib == 1536u);
        assert(c.proc_cap_mib == 5632u);
        assert(c.alloc_cap_mib == 6144u);
        assert(c.global_alloc_cap_mib == 8192u);
    }

    // 2. 16 GiB standard (~13 GiB max_mem) scales proportionally below 24 GiB ceilings.
    {
        const auto c = nativeAdrenoDeriveAdaptiveCaps(13ull * GiB);
        assert(c.paged_cap_mib == 4392u);
        assert(c.ws_reserve_mib == 931u);
        assert(c.proc_cap_mib == 3461u);
        assert(c.proc_cap_mib <= c.paged_cap_mib - c.ws_reserve_mib);
        assert(c.alloc_cap_mib == 3727u);
        assert(c.global_alloc_cap_mib == 5058u);
        assert(c.global_alloc_cap_mib >= c.alloc_cap_mib);
    }

    // 3. 16 GiB adopted (~14.72 GiB = 15,070 MiB with Tier 1A/B/C) scales cleanly.
    {
        const auto c = nativeAdrenoDeriveAdaptiveCaps(15070ull * MiB);
        assert(c.paged_cap_mib == 4973u);
        assert(c.ws_reserve_mib == 1054u);
        assert(c.proc_cap_mib == 3918u);
        assert(c.alloc_cap_mib == 4219u);
        assert(c.global_alloc_cap_mib == 5726u);
    }

    // 4. 12 GiB standard (8 GiB max_mem) & adopted (~10.72 GiB = 10,980 MiB).
    {
        const auto s12 = nativeAdrenoDeriveAdaptiveCaps(8ull * GiB);
        assert(s12.paged_cap_mib == 2703u);
        assert(s12.ws_reserve_mib == 573u);
        assert(s12.proc_cap_mib == 2129u);
        assert(s12.alloc_cap_mib == 2293u);
        assert(s12.global_alloc_cap_mib == 3112u);

        const auto a12 = nativeAdrenoDeriveAdaptiveCaps(10980ull * MiB);
        assert(a12.paged_cap_mib == 3623u);
        assert(a12.ws_reserve_mib == 768u);
        assert(a12.proc_cap_mib == 2854u);
        assert(a12.alloc_cap_mib == 3074u);
        assert(a12.global_alloc_cap_mib == 4172u);
    }

    // 5. 8 GiB standard (5 GiB = 5118 MiB) & adopted (~6.72 GiB = 6880 MiB).
    {
        const auto s8 = nativeAdrenoDeriveAdaptiveCaps(5118ull * MiB);
        assert(s8.paged_cap_mib == 1792u);
        assert(s8.ws_reserve_mib == 512u);
        assert(s8.proc_cap_mib == 1280u);
        assert(s8.alloc_cap_mib == 1433u);
        assert(s8.global_alloc_cap_mib == 1944u);

        const auto a8 = nativeAdrenoDeriveAdaptiveCaps(6880ull * MiB);
        assert(a8.paged_cap_mib == 2270u);
        assert(a8.ws_reserve_mib == 512u);
        assert(a8.proc_cap_mib == 1758u);
        assert(a8.alloc_cap_mib == 1926u);
        assert(a8.global_alloc_cap_mib == 2614u);
    }

    // 6. Degenerate low / huge RAM clamps safely.
    {
        const auto lo = nativeAdrenoDeriveAdaptiveCaps(0);
        assert(lo.paged_cap_mib == 1792u && lo.ws_reserve_mib == 512u &&
               lo.proc_cap_mib == 1024u && lo.alloc_cap_mib == 1280u && lo.global_alloc_cap_mib == 1792u);
        const auto hi = nativeAdrenoDeriveAdaptiveCaps(64ull * GiB);
        assert(hi.paged_cap_mib == 7168u && hi.ws_reserve_mib == 1536u &&
               hi.proc_cap_mib == 5632u && hi.alloc_cap_mib == 6144u && hi.global_alloc_cap_mib == 8192u);
    }

    // 7. Shared 24 GiB profile (piano-gpu-mem-proc-cap-mib=5632, cap unset):
    //    stays 5632 on 24 GiB, clamps to paged - ws_reserve on 8 / 12 / 16 GiB.
    {
        NativeAdrenoCapOverrides profile{};
        profile.has_proc_cap = true;
        profile.proc_cap_mib = 5632u;

        const auto on24 = nativeAdrenoResolveAdaptiveCaps(22ull * GiB, profile);
        assert(on24.paged_cap_mib == 7168u && on24.ws_reserve_mib == 1536u && on24.proc_cap_mib == 5632u);

        const auto on16 = nativeAdrenoResolveAdaptiveCaps(13ull * GiB, profile);
        assert(on16.paged_cap_mib == 4392u && on16.ws_reserve_mib == 931u && on16.proc_cap_mib == 3461u);

        const auto on12 = nativeAdrenoResolveAdaptiveCaps(8ull * GiB, profile);
        assert(on12.paged_cap_mib == 2703u && on12.ws_reserve_mib == 573u && on12.proc_cap_mib == 2130u);

        const auto on8 = nativeAdrenoResolveAdaptiveCaps(6880ull * MiB, profile);
        assert(on8.paged_cap_mib == 2270u && on8.ws_reserve_mib == 512u && on8.proc_cap_mib == 1758u);
    }

    // 8. Explicit overrides win, alloc-cap=0 disables soft cap, fixed_legacy_24g preserves legacy zeros.
    {
        NativeAdrenoCapOverrides explicit_ov{};
        explicit_ov.has_paged_cap = true; explicit_ov.paged_cap_mib = 6000u;
        explicit_ov.has_ws_reserve = true; explicit_ov.ws_reserve_mib = 1000u;
        explicit_ov.has_proc_cap = true; explicit_ov.proc_cap_mib = 4800u;
        explicit_ov.has_alloc_cap = true; explicit_ov.alloc_cap_mib = 0u;
        explicit_ov.has_global_alloc_cap = true; explicit_ov.global_alloc_cap_mib = 7000u;
        const auto c = nativeAdrenoResolveAdaptiveCaps(13ull * GiB, explicit_ov);
        assert(c.paged_cap_mib == 6000u && c.ws_reserve_mib == 1000u && c.proc_cap_mib == 4800u &&
               c.alloc_cap_mib == 0u && c.global_alloc_cap_mib == 7000u);

        NativeAdrenoCapOverrides fixed{};
        fixed.fixed_legacy_24g = true;
        const auto lf = nativeAdrenoResolveAdaptiveCaps(13ull * GiB, fixed);
        assert(lf.paged_cap_mib == 0u && lf.ws_reserve_mib == 0u && lf.proc_cap_mib == 0u &&
               lf.alloc_cap_mib == 6144u && lf.global_alloc_cap_mib == 0u);
    }

    // 9. Global alloc cap always >= explicit non-zero alloc cap; ws_reserve < paged_cap.
    {
        NativeAdrenoCapOverrides tight{};
        tight.has_paged_cap = true; tight.paged_cap_mib = 2000u;
        tight.has_ws_reserve = true; tight.ws_reserve_mib = 2500u;
        tight.has_alloc_cap = true; tight.alloc_cap_mib = 6000u;
        const auto c = nativeAdrenoResolveAdaptiveCaps(13ull * GiB, tight);
        assert(c.ws_reserve_mib == 500u);
        assert(c.global_alloc_cap_mib == 6000u);
    }

    std::printf("PASS: adaptive GPU caps (8/12/16/24 GiB scaling, 24 GiB parity, profile clamp, overrides, fixed fallback)\n");
    return 0;
}
