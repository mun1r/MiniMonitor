#include "SystemMonitor.h"

#ifdef NDEBUG
#error "test_core.c must be compiled without NDEBUG; assert() would be a no-op"
#endif
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static void assert_near(double a, double b, double eps) {
    assert(fabs(a - b) <= eps);
}

static void test_energy_unit_scale(void) {
    assert_near(mm_energy_unit_scale("J"), 1.0, 1e-12);
    assert_near(mm_energy_unit_scale("mJ"), 1e-3, 1e-12);
    assert_near(mm_energy_unit_scale("uJ"), 1e-6, 1e-12);
    assert_near(mm_energy_unit_scale("\xC2\xB5J"), 1e-6, 1e-12); // µJ UTF-8
    assert_near(mm_energy_unit_scale("nJ"), 1e-9, 1e-15);
    // Absent/unknown units are rejected, never guessed as mJ.
    assert(mm_energy_unit_scale("") < 0.0);
    assert(mm_energy_unit_scale(NULL) < 0.0);
    assert(mm_energy_unit_scale("kJ") < 0.0);
}

static void test_ioreport_channel_kind(void) {
    assert(mm_ioreport_channel_kind("CPU Energy") == 1);
    assert(mm_ioreport_channel_kind("ECPU CPU Energy") == 1);
    assert(mm_ioreport_channel_kind("GPU Energy") == 2);
    assert(mm_ioreport_channel_kind("ANE0") == 3);
    assert(mm_ioreport_channel_kind("DRAM0") == 4);
    assert(mm_ioreport_channel_kind("GPU") == 5);
    assert(mm_ioreport_channel_kind("Package Energy") == 6);
    assert(mm_ioreport_channel_kind("DCS") == 7);
    assert(mm_ioreport_channel_kind("GPU SRAM") == 0);
    assert(mm_ioreport_channel_kind("Other") == 0);
    assert(mm_ioreport_channel_kind("") == 0);
    assert(mm_ioreport_channel_kind(NULL) == 0);
}

static void test_clpc_m4_energy_ids(void) {
    uint64_t ids[6] = {0};
    assert(mm_clpc_m4_energy_ids("com.apple.driver.AppleT8132CLPC", 27, ids));
    // Full IDs: (table index << 32) | low identifier, CPU/GPU/ANE/DRAM/DCS/package.
    assert(ids[0] == 0x000000104a854d94ULL);
    assert(ids[1] == 0x000000193b3e3b79ULL);
    assert(ids[2] == 0x000000181ff4a9ecULL);
    assert(ids[3] == 0x0000001a9a44d225ULL);
    assert(ids[4] == 0x0000001b0d8002b6ULL);
    assert(ids[5] == 0x000000096ab990d0ULL);
    // Unknown driver or OS major version: never guess counters.
    assert(!mm_clpc_m4_energy_ids("com.apple.driver.AppleT6041CLPC", 27, ids));
    assert(!mm_clpc_m4_energy_ids("AppleT8132CLPC", 27, ids));
    assert(!mm_clpc_m4_energy_ids("com.apple.driver.AppleT8132CLPC", 26, ids));
    assert(!mm_clpc_m4_energy_ids("com.apple.driver.AppleT8132CLPC", 28, ids));
    assert(!mm_clpc_m4_energy_ids(NULL, 27, ids));
    assert(!mm_clpc_m4_energy_ids("com.apple.driver.AppleT8132CLPC", 27, NULL));
}

static void test_soc_power_plausibility(void) {
    // Sustained all-core load: CPU dominates, package covers components + DCS.
    assert(mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.8, 11.2, true, 5.0));
    // Idle: small but nonzero always-on rails, ANE/GPU may sit at 0.
    assert(mm_soc_power_sample_is_plausible(0.25, 0.05, 0.0, 0.35, 0.8, true, 6.0));
    // No package counter: component sum is the package.
    assert(mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.8, 0.0, false, 5.0));
    // The macOS 27 frozen-Energy-Model signature from the M4 screenshot:
    // CPU/ANE/DRAM exactly 0 beside a live GPU rail is unavailable, not 0 W.
    assert(!mm_soc_power_sample_is_plausible(0.0, 0.18, 0.0, 0.0, 0.2, false, 5.0));
    assert(!mm_soc_power_sample_is_plausible(0.0, 0.18, 0.0, 0.4, 0.6, false, 5.0));
    assert(!mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.0, 10.0, false, 5.0));
    // Frozen-counter catch-up jump divided by one interval.
    assert(!mm_soc_power_sample_is_plausible(2400.0, 0.4, 0.0, 0.8, 2401.0, true, 5.0));
    assert(!mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.8, 900.0, true, 5.0));
    // Package far above components + plausible fabric is rejected.
    assert(!mm_soc_power_sample_is_plausible(1.0, 0.1, 0.0, 0.4, 70.0, true, 5.0));
    assert(!mm_soc_power_sample_is_plausible(70.0, 0.1, 0.0, 0.4, 71.0, true, 5.0));
    // Package below its own components cannot be a package total.
    assert(!mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.8, 5.0, true, 5.0));
    // Negative, non-finite, and bad elapsed values are rejected.
    assert(!mm_soc_power_sample_is_plausible(-1.0, 0.4, 0.0, 0.8, 0.0, false, 5.0));
    assert(!mm_soc_power_sample_is_plausible(NAN, 0.4, 0.0, 0.8, 0.0, false, 5.0));
    assert(!mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.8, 0.0, false, 0.1));
    assert(!mm_soc_power_sample_is_plausible(9.5, 0.4, 0.0, 0.8, 0.0, false, 3600.0));
}

static void test_power_presentation(void) {
    // SMC whole-system is preferred when both sources answer.
    MMPowerPresentation p = mm_power_presentation(true, 13.3, true, 7.7);
    assert(p.available && p.source == MM_POWER_SOURCE_SYSTEM_SMC);
    assert_near(p.watts, 13.3, 1e-9);
    assert(strcmp(mm_power_source_label(p.source), "System") == 0);

    // SoC package is the labeled fallback when SMC is unavailable or
    // carries an invalid value despite its availability flag.
    p = mm_power_presentation(false, 0.0, true, 7.7);
    assert(p.available && p.source == MM_POWER_SOURCE_SOC_IOREPORT);
    assert_near(p.watts, 7.7, 1e-9);
    assert(strcmp(mm_power_source_label(p.source), "SoC") == 0);
    p = mm_power_presentation(true, NAN, true, 7.7);
    assert(p.available && p.source == MM_POWER_SOURCE_SOC_IOREPORT);
    p = mm_power_presentation(true, 0.0, true, 7.7);
    assert(p.available && p.source == MM_POWER_SOURCE_SOC_IOREPORT);
    p = mm_power_presentation(true, -2.0, true, 7.7);
    assert(p.available && p.source == MM_POWER_SOURCE_SOC_IOREPORT);

    // Neither source: unavailable on every surface, never 0 W.
    p = mm_power_presentation(false, 0.0, false, 0.0);
    assert(!p.available && p.source == MM_POWER_SOURCE_NONE);
    assert(strcmp(mm_power_source_label(p.source), "Power") == 0);
    assert(strcmp(mm_power_source_label(99), "Power") == 0);

    // High wattage is still just a labeled reading: presentation has
    // no watt-derived severity (UI color comes from thermal state).
    p = mm_power_presentation(true, 65.0, false, 0.0);
    assert(p.available && p.source == MM_POWER_SOURCE_SYSTEM_SMC);
    assert_near(p.watts, 65.0, 1e-9);

    // History labels name the chart source and its ~5-6 min span.
    assert(strstr(mm_power_history_label(MM_POWER_SOURCE_SYSTEM_SMC),
                  "System") != NULL);
    assert(strstr(mm_power_history_label(MM_POWER_SOURCE_SOC_IOREPORT),
                  "SoC package") != NULL);
    assert(strstr(mm_power_history_label(MM_POWER_SOURCE_NONE),
                  "unavailable") != NULL);

    // Adapter: only a positive PDTR reading proves "Connected".
    assert(strcmp(mm_adapter_power_label(true), "Connected") == 0);
    assert(strcmp(mm_adapter_power_label(false), "Power unavailable") == 0);
}

static void test_power_history_state(void) {
    MMPowerHistoryState state;
    mm_power_history_state_init(&state);
    assert(state.source == MM_POWER_SOURCE_NONE);
    assert(state.consecutive_failures == 0);

    // Non-update ticks never push, lock, or count as failures: this is
    // the duplicate-point suppression for 2 s UI ticks between the
    // 5-6 s power updates.
    MMPowerHistoryDecision d = mm_power_history_state_update(
        &state, false, true, 3.7, true, 1.1);
    assert(!d.push_point && !d.clear_history && !d.relocked);
    assert(d.source == MM_POWER_SOURCE_NONE);
    assert(state.source == MM_POWER_SOURCE_NONE);

    // Initial lock prefers SMC, matching the headline presentation.
    d = mm_power_history_state_update(&state, true, true, 3.7, true, 1.1);
    assert(d.push_point && !d.clear_history && !d.relocked);
    assert(d.source == MM_POWER_SOURCE_SYSTEM_SMC);
    assert_near(d.value, 3.7, 1e-9);
    d = mm_power_history_state_update(&state, false, true, 3.8, true, 1.2);
    assert(!d.push_point && state.consecutive_failures == 0);

    // Locked-source failures push NAN gaps and do not relock before
    // the bound, even though the other source is live.
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 1.2);
    assert(d.push_point && isnan(d.value) && !d.relocked);
    assert(d.source == MM_POWER_SOURCE_SYSTEM_SMC);
    assert(state.consecutive_failures == 1);
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 1.3);
    assert(d.push_point && isnan(d.value) && !d.relocked);
    assert(state.consecutive_failures == 2);

    // Recovery before the bound resets the failure count, no clear.
    d = mm_power_history_state_update(&state, true, true, 4.0, true, 1.4);
    assert(d.push_point && !d.clear_history && !d.relocked);
    assert_near(d.value, 4.0, 1e-9);
    assert(state.consecutive_failures == 0);

    // Three consecutive failures relock to SoC and clear old points.
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 2.0);
    assert(isnan(d.value) && !d.relocked);
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 2.1);
    assert(isnan(d.value) && !d.relocked);
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 2.2);
    assert(d.push_point && d.clear_history && d.relocked);
    assert(d.source == MM_POWER_SOURCE_SOC_IOREPORT);
    assert_near(d.value, 2.2, 1e-9);
    assert(state.consecutive_failures == 0);

    // Relock works in the other direction too (SoC -> SMC).
    d = mm_power_history_state_update(&state, true, true, 5.0, false, 0.0);
    assert(isnan(d.value) && !d.relocked);
    d = mm_power_history_state_update(&state, true, true, 5.1, false, 0.0);
    assert(isnan(d.value) && !d.relocked);
    d = mm_power_history_state_update(&state, true, true, 5.2, false, 0.0);
    assert(d.clear_history && d.relocked);
    assert(d.source == MM_POWER_SOURCE_SYSTEM_SMC);
    assert_near(d.value, 5.2, 1e-9);

    // Failures past the bound with no live alternative keep gapping;
    // when the alternative appears, relock is immediate.
    for (int i = 0; i < MM_POWER_HISTORY_RELOCK_FAILURES + 2; i++) {
        d = mm_power_history_state_update(&state, true,
                                          false, 0.0, false, 0.0);
        assert(d.push_point && isnan(d.value) && !d.relocked);
        assert(d.source == MM_POWER_SOURCE_SYSTEM_SMC);
    }
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 3.0);
    assert(d.clear_history && d.relocked);
    assert(d.source == MM_POWER_SOURCE_SOC_IOREPORT);

    // An invalid locked value counts as a failure; an invalid other
    // value cannot be relocked to.
    d = mm_power_history_state_update(&state, true, true, NAN, true, NAN);
    assert(d.push_point && isnan(d.value) && !d.relocked);
    assert(state.consecutive_failures == 1);

    // Wake/reset forgets lock and failures; the next update locks
    // fresh and pushes exactly one point (caller cleared the chart).
    mm_power_history_state_reset(&state);
    assert(state.source == MM_POWER_SOURCE_NONE);
    assert(state.consecutive_failures == 0);
    d = mm_power_history_state_update(&state, true, true, 3.1, true, 0.9);
    assert(d.push_point && !d.clear_history && !d.relocked);
    assert(d.source == MM_POWER_SOURCE_SYSTEM_SMC);
    assert_near(d.value, 3.1, 1e-9);

    // Neither source at first lock: NAN gap, still unlocked, then the
    // first live source locks (SoC here, SMC still down).
    mm_power_history_state_reset(&state);
    d = mm_power_history_state_update(&state, true, false, 0.0, false, 0.0);
    assert(d.push_point && isnan(d.value));
    assert(d.source == MM_POWER_SOURCE_NONE);
    d = mm_power_history_state_update(&state, true, false, 0.0, true, 1.0);
    assert(d.push_point && !d.clear_history);
    assert(d.source == MM_POWER_SOURCE_SOC_IOREPORT);
    assert_near(d.value, 1.0, 1e-9);
}

static void test_setup_retry_state(void) {
    MMSetupRetryState state;
    mm_setup_retry_state_init(&state);
    assert(state.consecutive_failures == 0);
    assert(mm_setup_retry_due(&state, 100.0));

    // Backoff progression and cap: 10/20/40/80/160/300/300.
    assert_near(mm_setup_retry_delay_seconds(0), 0.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(1), 10.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(2), 20.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(3), 40.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(4), 80.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(5), 160.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(6), 300.0, 1e-9);
    assert_near(mm_setup_retry_delay_seconds(100), 300.0, 1e-9);

    assert_near(mm_setup_retry_record_failure(&state, 100.0), 10.0, 1e-9);
    assert(!mm_setup_retry_due(&state, 109.999));
    assert(mm_setup_retry_due(&state, 110.0));
    assert_near(mm_setup_retry_record_failure(&state, 110.0), 20.0, 1e-9);
    assert(!mm_setup_retry_due(&state, 129.999));
    assert(mm_setup_retry_due(&state, 130.0));

    // Wake forces a prompt attempt but keeps the failure count, so a
    // still-broken subsystem backs off further after that attempt.
    mm_setup_retry_force_due(&state);
    assert(state.consecutive_failures == 2);
    assert(mm_setup_retry_due(&state, 115.0));
    assert_near(mm_setup_retry_record_failure(&state, 115.0), 40.0, 1e-9);
    assert(!mm_setup_retry_due(&state, 154.999));
    assert(mm_setup_retry_due(&state, 155.0));

    // Success resets both the count and the schedule.
    mm_setup_retry_record_success(&state);
    assert(state.consecutive_failures == 0);
    assert(mm_setup_retry_due(&state, 115.0));
    assert_near(mm_setup_retry_record_failure(&state, 200.0), 10.0, 1e-9);

    // Invalid inputs never schedule or report due.
    assert(!mm_setup_retry_due(NULL, 0.0));
    assert(!mm_setup_retry_due(&state, NAN));
    assert_near(mm_setup_retry_record_failure(NULL, 0.0), 0.0, 1e-9);
    assert_near(mm_setup_retry_record_failure(&state, NAN), 0.0, 1e-9);
}

static void test_interface_type_cache(void) {
    MMInterfaceTypeCache cache;
    MMNetInterfaceType type = MM_INTERFACE_TYPE_UNKNOWN;
    mm_interface_type_cache_init(&cache);
    assert(!mm_interface_type_cache_lookup(&cache, "en0", 100.0, &type));
    assert(type == MM_INTERFACE_TYPE_UNKNOWN);

    // Authoritative Ethernet is cached for the positive TTL, then
    // expires so a reused BSD name is revalidated.
    mm_interface_type_cache_store(&cache, "en0", MM_INTERFACE_TYPE_ETHERNET,
                                  true, 100.0);
    assert(mm_interface_type_cache_lookup(&cache, "en0", 100.0, &type));
    assert(type == MM_INTERFACE_TYPE_ETHERNET);
    assert(mm_interface_type_cache_lookup(
        &cache, "en0", 100.0 + MM_INTERFACE_TYPE_POSITIVE_TTL_SECONDS - 0.001,
        &type));
    assert(!mm_interface_type_cache_lookup(
        &cache, "en0", 100.0 + MM_INTERFACE_TYPE_POSITIVE_TTL_SECONDS, &type));
    assert(type == MM_INTERFACE_TYPE_UNKNOWN);

    // Fallback Other (adapter seen before SystemConfiguration knows it)
    // expires after the short TTL, so Ethernet can appear without a
    // relaunch. Authoritative Other gets the same short TTL.
    mm_interface_type_cache_store(&cache, "en7", MM_INTERFACE_TYPE_OTHER,
                                  false, 200.0);
    assert(mm_interface_type_cache_lookup(&cache, "en7", 200.0, &type));
    assert(type == MM_INTERFACE_TYPE_OTHER);
    assert(!mm_interface_type_cache_lookup(
        &cache, "en7", 200.0 + MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS, &type));
    mm_interface_type_cache_store(&cache, "en7", MM_INTERFACE_TYPE_OTHER,
                                  true, 300.0);
    assert(!mm_interface_type_cache_lookup(
        &cache, "en7", 300.0 + MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS, &type));

    // Fallback Wi-Fi (CoreWLAN name match) is also short-lived;
    // authoritative Wi-Fi gets the positive TTL.
    mm_interface_type_cache_store(&cache, "en1", MM_INTERFACE_TYPE_WIFI,
                                  false, 400.0);
    assert(!mm_interface_type_cache_lookup(
        &cache, "en1", 400.0 + MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS, &type));
    mm_interface_type_cache_store(&cache, "en1", MM_INTERFACE_TYPE_WIFI,
                                  true, 500.0);
    assert(mm_interface_type_cache_lookup(
        &cache, "en1", 500.0 + MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS, &type));
    assert(type == MM_INTERFACE_TYPE_WIFI);

    // Re-storing the same name replaces it in place; unknown is never
    // stored; wake invalidation drops everything.
    mm_interface_type_cache_store(&cache, "en1", MM_INTERFACE_TYPE_ETHERNET,
                                  true, 600.0);
    assert(mm_interface_type_cache_lookup(&cache, "en1", 600.0, &type));
    assert(type == MM_INTERFACE_TYPE_ETHERNET);
    mm_interface_type_cache_store(&cache, "en9", MM_INTERFACE_TYPE_UNKNOWN,
                                  true, 600.0);
    assert(!mm_interface_type_cache_lookup(&cache, "en9", 600.0, &type));
    mm_interface_type_cache_invalidate(&cache);
    assert(!mm_interface_type_cache_lookup(&cache, "en1", 600.0, &type));

    // More than the old 8 slots must coexist: a Mac with >8 up
    // non-physical interfaces (awdl/llw/bridge/utun/anpi/...) used to
    // evict them from each other every tick, and each miss re-ran a
    // full SCNetworkInterfaceCopyAll(). 40 mixed entries all stay.
    mm_interface_type_cache_invalidate(&cache);
    char name[16];
    for (int i = 0; i < 40; i++) {
        snprintf(name, sizeof(name), "if%d", i);
        mm_interface_type_cache_store(
            &cache, name,
            i % 3 == 0 ? MM_INTERFACE_TYPE_OTHER
                       : MM_INTERFACE_TYPE_ETHERNET,
            true, 700.0);
    }
    for (int i = 0; i < 40; i++) {
        snprintf(name, sizeof(name), "if%d", i);
        assert(mm_interface_type_cache_lookup(&cache, name, 700.0, &type));
    }

    // Eviction bounds the cache at its fixed size and takes the
    // soonest-expiring entry first, so short-TTL Other entries go
    // before authoritative ones.
    mm_interface_type_cache_invalidate(&cache);
    for (int i = 0; i < MM_INTERFACE_TYPE_CACHE_SIZE; i++) {
        snprintf(name, sizeof(name), "en%d", i);
        mm_interface_type_cache_store(&cache, name,
                                      MM_INTERFACE_TYPE_ETHERNET, true, 800.0);
    }
    mm_interface_type_cache_store(&cache, "awdl0", MM_INTERFACE_TYPE_OTHER,
                                  true, 800.0);
    assert(!mm_interface_type_cache_lookup(&cache, "en0", 800.0, &type));
    assert(mm_interface_type_cache_lookup(&cache, "awdl0", 800.0, &type));
    assert(type == MM_INTERFACE_TYPE_OTHER);
    mm_interface_type_cache_store(&cache, "en100",
                                  MM_INTERFACE_TYPE_ETHERNET, true, 800.0);
    assert(!mm_interface_type_cache_lookup(&cache, "awdl0", 800.0, &type));
    assert(mm_interface_type_cache_lookup(&cache, "en100", 800.0, &type));

    // An expired slot is reused before any live entry is evicted.
    mm_interface_type_cache_invalidate(&cache);
    for (int i = 0; i < MM_INTERFACE_TYPE_CACHE_SIZE; i++) {
        snprintf(name, sizeof(name), "en%d", i);
        mm_interface_type_cache_store(
            &cache, name,
            i == 0 ? MM_INTERFACE_TYPE_OTHER : MM_INTERFACE_TYPE_ETHERNET,
            true, 900.0);
    }
    double after_other_ttl = 900.0 + MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS;
    mm_interface_type_cache_store(&cache, "utun3", MM_INTERFACE_TYPE_OTHER,
                                  true, after_other_ttl);
    assert(mm_interface_type_cache_lookup(&cache, "en1", after_other_ttl,
                                          &type));
    assert(type == MM_INTERFACE_TYPE_ETHERNET);
    assert(mm_interface_type_cache_lookup(&cache, "utun3", after_other_ttl,
                                          &type));

    // Index->name revalidation cadence: fresh names are trusted,
    // stale/backwards/invalid timestamps re-resolve.
    assert(!mm_interface_name_check_due(1000.0, 1000.0));
    assert(!mm_interface_name_check_due(
        1000.0, 1000.0 + MM_INTERFACE_NAME_CHECK_INTERVAL_SECONDS - 0.001));
    assert(mm_interface_name_check_due(
        1000.0, 1000.0 + MM_INTERFACE_NAME_CHECK_INTERVAL_SECONDS));
    assert(mm_interface_name_check_due(1000.0, 999.0));
    assert(mm_interface_name_check_due(-1000.0, 1000.0));
    assert(mm_interface_name_check_due(NAN, 1000.0));
    assert(mm_interface_name_check_due(1000.0, NAN));
}

static void test_history_push(void) {
    double buf[MM_HISTORY_LEN];
    int count = 0;
    for (int i = 0; i < MM_HISTORY_LEN + 10; i++) {
        mm_history_push(buf, &count, (double)i);
    }
    assert(count == MM_HISTORY_LEN);
    assert_near(buf[0], 10.0, 1e-9);
    assert_near(buf[MM_HISTORY_LEN - 1], (double)(MM_HISTORY_LEN + 9), 1e-9);

    // Corrupt counts are clamped back into range instead of writing
    // out of bounds; NULL inputs are ignored.
    count = -5;
    mm_history_push(buf, &count, 1.0);
    assert(count == 1);
    assert_near(buf[0], 1.0, 1e-9);
    count = MM_HISTORY_LEN + 100;
    mm_history_push(buf, &count, 2.0);
    assert(count == MM_HISTORY_LEN);
    assert_near(buf[MM_HISTORY_LEN - 1], 2.0, 1e-9);
    mm_history_push(NULL, &count, 3.0);
    mm_history_push(buf, NULL, 3.0);
}

static void test_formatters_and_labels(void) {
    char buf[64];
    mm_format_rate(-5.0, buf, sizeof(buf));
    assert(strcmp(buf, "0 B/s") == 0);
    mm_format_rate(512.0, buf, sizeof(buf));
    assert(strcmp(buf, "512 B/s") == 0);
    mm_format_rate(999.4, buf, sizeof(buf));
    assert(strcmp(buf, "999 B/s") == 0);
    mm_format_rate(999.5, buf, sizeof(buf));
    assert(strcmp(buf, "1 KB/s") == 0);
    mm_format_rate(2000.0, buf, sizeof(buf));
    assert(strcmp(buf, "2 KB/s") == 0);
    mm_format_rate(999499.0, buf, sizeof(buf));
    assert(strcmp(buf, "999 KB/s") == 0);
    mm_format_rate(999500.0, buf, sizeof(buf));
    assert(strcmp(buf, "1.0 MB/s") == 0);
    mm_format_rate(2.5 * 1e6, buf, sizeof(buf));
    assert(strcmp(buf, "2.5 MB/s") == 0);
    mm_format_rate(999949999.0, buf, sizeof(buf));
    assert(strcmp(buf, "999.9 MB/s") == 0);
    mm_format_rate(999950000.0, buf, sizeof(buf));
    assert(strcmp(buf, "1.00 GB/s") == 0);
    mm_format_rate(2.5 * 1e9, buf, sizeof(buf));
    assert(strcmp(buf, "2.50 GB/s") == 0);

    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureNormal), "Normal") == 0);
    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureWarning), "Warning") == 0);
    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureCritical), "Critical") == 0);
    // Raw sysctl values map explicitly; Normal (1) must not fall into
    // the unknown branch (PR #25 regression).
    assert(mm_memory_pressure_from_raw(1) == MMMemoryPressureNormal);
    assert(mm_memory_pressure_from_raw(2) == MMMemoryPressureWarning);
    assert(mm_memory_pressure_from_raw(4) == MMMemoryPressureCritical);
    assert(mm_memory_pressure_from_raw(0) == MMMemoryPressureUnknown);
    assert(mm_memory_pressure_from_raw(3) == MMMemoryPressureUnknown);
    assert(mm_memory_pressure_from_raw(-1) == MMMemoryPressureUnknown);

    // SMC acceptance is KERN_SUCCESS + zero result byte only; no
    // echoed-key/full-size-output requirement may creep back in.
    assert(mm_smc_response_ok(true, 0));
    assert(!mm_smc_response_ok(true, 0x84));
    assert(!mm_smc_response_ok(false, 0));

    assert(strcmp(mm_wifi_quality_label(false, false, 0), "Off") == 0);
    assert(strcmp(mm_wifi_quality_label(true, false, 0), "Disconnected") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -40), "Excellent") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -60), "Good") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -72), "Fair") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -85), "Weak") == 0);
}

static void test_speed_test_throughput(void) {
    // networkQuality reports bits/second; both directions must be finite,
    // nonnegative, sane, and not both zero. One exact zero is valid.
    assert(mm_speed_test_throughputs_valid(100.0e6, 20.0e6));
    assert(mm_speed_test_throughputs_valid(0.0, 1.0));
    assert(mm_speed_test_throughputs_valid(1.0, 0.0));
    assert(mm_speed_test_throughputs_valid(1.0e12, 1.0e12));
    assert(!mm_speed_test_throughputs_valid(0.0, 0.0));
    assert(!mm_speed_test_throughputs_valid(-1.0, 1.0));
    assert(!mm_speed_test_throughputs_valid(1.0, -1.0));
    assert(!mm_speed_test_throughputs_valid(NAN, 1.0));
    assert(!mm_speed_test_throughputs_valid(1.0, INFINITY));
    assert(!mm_speed_test_throughputs_valid(1.0e12 + 1.0, 1.0));

    char buf[64];
    // A positive sub-0.5 Mbps value must never collapse to "0".
    mm_format_mbps_value(0.0, buf, sizeof(buf));
    assert(strcmp(buf, "0.00") == 0);
    mm_format_mbps_value(1.0, buf, sizeof(buf));
    assert(strcmp(buf, "<0.01") == 0);
    mm_format_mbps_value(4999.0, buf, sizeof(buf));
    assert(strcmp(buf, "<0.01") == 0);
    mm_format_mbps_value(420000.0, buf, sizeof(buf));
    assert(strcmp(buf, "0.42") == 0);
    mm_format_mbps_value(994999.0, buf, sizeof(buf));
    assert(strcmp(buf, "0.99") == 0);
    mm_format_mbps_value(995000.0, buf, sizeof(buf));
    assert(strcmp(buf, "1.0") == 0);
    mm_format_mbps_value(9949999.0, buf, sizeof(buf));
    assert(strcmp(buf, "9.9") == 0);
    mm_format_mbps_value(9950000.0, buf, sizeof(buf));
    assert(strcmp(buf, "10") == 0);
    mm_format_mbps_value(123456789.0, buf, sizeof(buf));
    assert(strcmp(buf, "123") == 0);
    mm_format_mbps_value(1.0e12, buf, sizeof(buf));
    assert(strcmp(buf, "1000000") == 0);
    // Invalid input is unavailable, never a fabricated zero.
    mm_format_mbps_value(-1.0, buf, sizeof(buf));
    assert(strcmp(buf, "--") == 0);
    mm_format_mbps_value(NAN, buf, sizeof(buf));
    assert(strcmp(buf, "--") == 0);
    mm_format_mbps_value(INFINITY, buf, sizeof(buf));
    assert(strcmp(buf, "--") == 0);
}

static void test_clamp(void) {
    assert_near(mm_clamp(-5.0, 0.0, 100.0), 0.0, 1e-9);
    assert_near(mm_clamp(42.5, 0.0, 100.0), 42.5, 1e-9);
    assert_near(mm_clamp(150.0, 0.0, 100.0), 100.0, 1e-9);
    assert_near(mm_clamp(NAN, 0.0, 100.0), 0.0, 1e-9);
    assert_near(mm_clamp(INFINITY, 0.0, 100.0), 100.0, 1e-9);
    assert_near(mm_clamp(-INFINITY, 0.0, 100.0), 0.0, 1e-9);
}

static void test_edge_cases(void) {
    char buf[64];
    mm_format_rate(INFINITY, buf, sizeof(buf));
    assert(strcmp(buf, "0 B/s") == 0);
    mm_format_rate(NAN, buf, sizeof(buf));
    assert(strcmp(buf, "0 B/s") == 0);
    assert(mm_energy_unit_scale("kJ") < 0.0);
    // Wi-Fi label boundaries are inclusive.
    assert(strcmp(mm_wifi_quality_label(true, true, -50), "Excellent") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -65), "Good") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -75), "Fair") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, -76), "Weak") == 0);

    // Session byte formatter (decimal, Apple file-size convention)
    // & NVMe data units -> TB conversion.
    mm_format_bytes(512, buf, sizeof(buf));
    assert(strcmp(buf, "512 B") == 0);
    mm_format_bytes(74 * 1000, buf, sizeof(buf));
    assert(strcmp(buf, "74 KB") == 0);
    mm_format_bytes(3200000, buf, sizeof(buf));
    assert(strcmp(buf, "3.2 MB") == 0);
    mm_format_bytes(2000000000ULL, buf, sizeof(buf));
    assert(strcmp(buf, "2.00 GB") == 0);
    mm_format_bytes(1500000000000ULL, buf, sizeof(buf));
    assert(strcmp(buf, "1.50 TB") == 0);
    // Promotion at each tier's rounding boundary, never "1000 KB".
    mm_format_bytes(999499, buf, sizeof(buf));
    assert(strcmp(buf, "999 KB") == 0);
    mm_format_bytes(999500, buf, sizeof(buf));
    assert(strcmp(buf, "1.0 MB") == 0);
    mm_format_bytes(999949999ULL, buf, sizeof(buf));
    assert(strcmp(buf, "999.9 MB") == 0);
    mm_format_bytes(999950000ULL, buf, sizeof(buf));
    assert(strcmp(buf, "1.00 GB") == 0);
    assert_near(mm_nvme_data_units_to_tb(10000000ULL, 0), 5.12, 1e-6);
    // The 128-bit high word contributes; it is not truncated away.
    assert_near(mm_nvme_data_units_to_tb(0, 1),
                18446744073709551616.0 * 512000.0 / 1e12, 1.0);

    // Unknown pressure enum is Unknown, never guessed Normal; RSSI 0/positive is
    // not a connected reading.
    assert(strcmp(mm_memory_pressure_label((MMMemoryPressure)99),
                  "Unknown") == 0);
    assert(strcmp(mm_memory_pressure_label(MMMemoryPressureUnknown),
                  "Unknown") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, 0),
                  "Disconnected") == 0);
    assert(strcmp(mm_wifi_quality_label(true, true, 20),
                  "Disconnected") == 0);

    // Formatters respect small buffers and never write through NULL.
    char tiny[4];
    mm_format_bytes(1500000000000ULL, tiny, sizeof(tiny));
    assert(tiny[sizeof(tiny) - 1] == '\0');
    assert(strlen(tiny) < sizeof(tiny));
    mm_format_rate(2048.0, NULL, 64);
    mm_format_rate(2048.0, buf, 0);
}

static void test_extracted_formatters(void) {
    char buf[64];
    mm_format_uptime(0.0, buf, sizeof(buf));
    assert(strcmp(buf, "0m") == 0);
    mm_format_uptime(59.9, buf, sizeof(buf));
    assert(strcmp(buf, "0m") == 0);
    mm_format_uptime(26.0 * 60.0, buf, sizeof(buf));
    assert(strcmp(buf, "26m") == 0);
    mm_format_uptime(4.0 * 3600.0 + 26.0 * 60.0, buf, sizeof(buf));
    assert(strcmp(buf, "4h 26m") == 0);
    mm_format_uptime(28.0 * 3600.0 + 26.0 * 60.0, buf, sizeof(buf));
    assert(strcmp(buf, "1d 4h 26m") == 0);
    mm_format_uptime(-5.0, buf, sizeof(buf));
    assert(strcmp(buf, "0m") == 0);
    mm_format_uptime(NAN, buf, sizeof(buf));
    assert(strcmp(buf, "0m") == 0);
    mm_format_uptime(INFINITY, buf, sizeof(buf));
    assert(strcmp(buf, "0m") == 0);

    mm_format_link_speed(0.0, buf, sizeof(buf));
    assert(strcmp(buf, "-") == 0);
    mm_format_link_speed(NAN, buf, sizeof(buf));
    assert(strcmp(buf, "-") == 0);
    mm_format_link_speed(500.0, buf, sizeof(buf));
    assert(strcmp(buf, "500 bps") == 0);
    mm_format_link_speed(100000.0, buf, sizeof(buf));
    assert(strcmp(buf, "100 Kbps") == 0);
    mm_format_link_speed(100000000.0, buf, sizeof(buf));
    assert(strcmp(buf, "100 Mbps") == 0);
    mm_format_link_speed(1000000000.0, buf, sizeof(buf));
    assert(strcmp(buf, "1 Gbps") == 0);
    mm_format_link_speed(2500000000.0, buf, sizeof(buf));
    assert(strcmp(buf, "2.5 Gbps") == 0);
    mm_format_link_speed(10000000000.0, buf, sizeof(buf));
    assert(strcmp(buf, "10 Gbps") == 0);

    // ProcessInfo.ThermalState raw values; unknown reads as Unknown.
    assert(strcmp(mm_thermal_state_label(0), "Nominal") == 0);
    assert(strcmp(mm_thermal_state_label(1), "Fair") == 0);
    assert(strcmp(mm_thermal_state_label(2), "Serious") == 0);
    assert(strcmp(mm_thermal_state_label(3), "Critical") == 0);
    assert(strcmp(mm_thermal_state_label(99), "Unknown") == 0);
    assert(strcmp(mm_thermal_state_label(-1), "Unknown") == 0);
}

static void test_disk_io_state(void) {
    MMDiskIOState state;
    MMDiskIOResult result;
    mm_disk_io_state_init(&state);

    // First sample: baselines only, session 0, rate N/A (never fake 0 B/s
    // as a measurement; rate_available carries that distinction).
    const MMDiskDriverSample first[] = {
        { 11, 1000, 2000 },
        { 22, 5000, 6000 },
    };
    assert(mm_disk_io_state_update(&state, first, 2, 100.0, &result));
    assert(result.available && !result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_BASELINE);
    assert(result.session_read_bytes == 0 && result.session_write_bytes == 0);

    // Normal interval, unchanged set: rate + session deltas.
    const MMDiskDriverSample second[] = {
        { 11, 3000, 2500 },
        { 22, 9000, 6500 },
    };
    assert(mm_disk_io_state_update(&state, second, 2, 102.0, &result));
    assert(result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_NONE);
    assert_near(result.read_bps, 3000.0, 1e-9);
    assert_near(result.write_bps, 500.0, 1e-9);
    assert(result.session_read_bytes == 6000);
    assert(result.session_write_bytes == 1000);

    // Plug-in: new driver baselines at first-seen counters, contributes
    // nothing yet, and the set change makes this tick's rate unavailable.
    // Existing drivers' session bytes keep accruing across the gap.
    const MMDiskDriverSample plugged[] = {
        { 11, 4000, 3000 },
        { 22, 10000, 7000 },
        { 33, 999999, 888888 },
    };
    assert(mm_disk_io_state_update(&state, plugged, 3, 104.0, &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_DRIVER_SET_CHANGED);
    assert(result.session_read_bytes == 8000);
    assert(result.session_write_bytes == 2000);

    // Next clean interval rates across all three drivers.
    const MMDiskDriverSample after_plug[] = {
        { 11, 5000, 3500 },
        { 22, 11000, 7500 },
        { 33, 1000999, 889888 },
    };
    assert(mm_disk_io_state_update(&state, after_plug, 3, 106.0, &result));
    assert(result.rate_available);
    assert_near(result.read_bps, 1500.0, 1e-9);
    assert_near(result.write_bps, 1000.0, 1e-9);
    assert(result.session_read_bytes == 11000);
    assert(result.session_write_bytes == 4000);

    // Unplug: removed driver's segment is finalized, not erased; rate N/A
    // for the set-change tick.
    const MMDiskDriverSample unplugged[] = {
        { 11, 6000, 4000 },
        { 22, 12000, 8000 },
    };
    assert(mm_disk_io_state_update(&state, unplugged, 2, 108.0, &result));
    assert(!result.rate_available);
    assert(result.session_read_bytes == 13000);
    assert(result.session_write_bytes == 5000);

    // Replug with a new registry ID: fresh baseline, prior finalized
    // session bytes survive, pre-plug counters are not counted.
    const MMDiskDriverSample replugged[] = {
        { 11, 7000, 4500 },
        { 22, 13000, 8500 },
        { 44, 5000000, 4000000 },
    };
    assert(mm_disk_io_state_update(&state, replugged, 3, 110.0, &result));
    assert(!result.rate_available);
    assert(result.session_read_bytes == 15000);
    assert(result.session_write_bytes == 6000);

    // Counter reset on one driver/direction: prior segment preserved,
    // that direction rebases, other direction keeps accruing, rate N/A.
    const MMDiskDriverSample reset[] = {
        { 11, 100, 5500 },
        { 22, 14000, 9000 },
        { 44, 5001000, 4001000 },
    };
    assert(mm_disk_io_state_update(&state, reset, 3, 112.0, &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_COUNTER_RESET);
    assert(result.session_read_bytes == 17000);
    assert(result.session_write_bytes == 8500);

    // Wake-style invalidation: session retained, next rate N/A, then clean.
    mm_disk_io_state_invalidate_rate(&state);
    const MMDiskDriverSample after_wake[] = {
        { 11, 1100, 6500 },
        { 22, 15000, 10000 },
        { 44, 5002000, 4002000 },
    };
    assert(mm_disk_io_state_update(&state, after_wake, 3, 200.0, &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_BASELINE);
    assert(result.session_read_bytes == 20000);
    assert(result.session_write_bytes == 11500);
    const MMDiskDriverSample clean[] = {
        { 11, 2100, 7500 },
        { 22, 16000, 11000 },
        { 44, 5003000, 4003000 },
    };
    assert(mm_disk_io_state_update(&state, clean, 3, 202.0, &result));
    assert(result.rate_available);
    assert_near(result.read_bps, 1500.0, 1e-9);

    // Long gap: session still accrues, rate unavailable, next tick clean.
    const MMDiskDriverSample long_gap[] = {
        { 11, 12100, 17500 },
        { 22, 26000, 21000 },
        { 44, 5013000, 4013000 },
    };
    assert(mm_disk_io_state_update(&state, long_gap, 3, 1000.0, &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_INTERVAL_TOO_LONG);
    assert(result.session_read_bytes == 53000);
}

static void test_disk_io_state_invalid(void) {
    MMDiskIOState state;
    MMDiskIOResult result;
    mm_disk_io_state_init(&state);
    const MMDiskDriverSample good[] = { { 7, 100, 100 } };
    assert(mm_disk_io_state_update(&state, good, 1, 10.0, &result));

    // No readable driver, zero ID, duplicate IDs, overflow: unavailable,
    // never partial totals, and session state survives for recovery.
    assert(!mm_disk_io_state_update(&state, good, 0, 12.0, &result));
    assert(!result.available && !result.rate_available);
    assert(result.unavailable_reason == MM_DISK_IO_REASON_ENUMERATION_FAILED);
    const MMDiskDriverSample zero_id[] = { { 0, 100, 100 } };
    assert(!mm_disk_io_state_update(&state, zero_id, 1, 12.0, &result));
    const MMDiskDriverSample duplicate[] = {
        { 7, 200, 200 },
        { 7, 300, 300 },
    };
    assert(!mm_disk_io_state_update(&state, duplicate, 2, 12.0, &result));
    MMDiskDriverSample overflow[MM_MAX_DISK_DRIVERS + 1];
    for (int i = 0; i < MM_MAX_DISK_DRIVERS + 1; i++) {
        overflow[i].registry_id = (uint64_t)(100 + i);
        overflow[i].read_bytes = 0;
        overflow[i].write_bytes = 0;
    }
    assert(!mm_disk_io_state_update(&state, overflow,
                                    MM_MAX_DISK_DRIVERS + 1, 12.0, &result));
    assert(!mm_disk_io_state_update(NULL, good, 1, 12.0, &result));
    assert(!mm_disk_io_state_update(&state, NULL, 1, 12.0, &result));
    assert(!mm_disk_io_state_update(&state, good, 1, NAN, &result));

    // Recovery after failures: session delta from the original baseline is
    // intact; the first recovered rate is N/A (continuity was broken).
    const MMDiskDriverSample recovered[] = { { 7, 1100, 2100 } };
    assert(mm_disk_io_state_update(&state, recovered, 1, 14.0, &result));
    assert(!result.rate_available);
    assert(result.session_read_bytes == 1000);
    assert(result.session_write_bytes == 2000);

    // Zero counters are valid readings for a fresh drive.
    MMDiskIOState fresh;
    mm_disk_io_state_init(&fresh);
    const MMDiskDriverSample zeros[] = { { 9, 0, 0 } };
    assert(mm_disk_io_state_update(&fresh, zeros, 1, 0.0, &result));
    assert(result.available && !result.rate_available);
    const MMDiskDriverSample still_zero[] = { { 9, 0, 0 } };
    assert(mm_disk_io_state_update(&fresh, still_zero, 1, 2.0, &result));
    assert(result.rate_available);
    assert_near(result.read_bps, 0.0, 1e-9);
    assert_near(result.write_bps, 0.0, 1e-9);

    // Session totals saturate at UINT64_MAX instead of wrapping when
    // finalized + live segments exceed the counter range.
    MMDiskIOState saturated;
    mm_disk_io_state_init(&saturated);
    const MMDiskDriverSample near_max[] = {
        { 1, 0, 0 },
        { 2, 0, 0 },
    };
    assert(mm_disk_io_state_update(&saturated, near_max, 2, 0.0, &result));
    const MMDiskDriverSample maxed[] = {
        { 1, UINT64_MAX, UINT64_MAX },
        { 2, UINT64_MAX, UINT64_MAX },
    };
    assert(mm_disk_io_state_update(&saturated, maxed, 2, 2.0, &result));
    assert(result.session_read_bytes == UINT64_MAX);
    assert(result.session_write_bytes == UINT64_MAX);
}

static void test_ux_timing_and_reason_labels(void) {
    // Restore window: inclusive bound, expiry, clock-adjustment and
    // invalid input handling.
    assert(mm_elapsed_within_window(1000.0, 1000.0, 30.0));
    assert(mm_elapsed_within_window(1000.0, 1030.0, 30.0));
    assert(!mm_elapsed_within_window(1000.0, 1030.001, 30.0));
    assert(mm_elapsed_within_window(1000.0, 999.0, 30.0));
    assert(!mm_elapsed_within_window(10000.0, 1000.0, 30.0));
    assert(!mm_elapsed_within_window(NAN, 1000.0, 30.0));
    assert(!mm_elapsed_within_window(1000.0, NAN, 30.0));
    assert(!mm_elapsed_within_window(1000.0, 1001.0, -1.0));
    assert(!mm_elapsed_within_window(1000.0, 1001.0, NAN));

    char buf[64];
    mm_format_age(-5.0, buf, sizeof(buf));
    assert(strcmp(buf, "just now") == 0);
    mm_format_age(44.0, buf, sizeof(buf));
    assert(strcmp(buf, "just now") == 0);
    mm_format_age(90.0, buf, sizeof(buf));
    assert(strcmp(buf, "2 min ago") == 0);
    mm_format_age(3599.0, buf, sizeof(buf));
    assert(strcmp(buf, "60 min ago") == 0);
    mm_format_age(3600.0, buf, sizeof(buf));
    assert(strcmp(buf, "1 h ago") == 0);
    mm_format_age(NAN, buf, sizeof(buf));
    assert(strcmp(buf, "just now") == 0);
    mm_format_age(120.0, NULL, 0);

    assert(strcmp(mm_disk_io_unavailable_label(
                      MM_DISK_IO_REASON_DRIVER_SET_CHANGED),
                  "drive set changed") == 0);
    assert(strcmp(mm_disk_io_unavailable_label(999), "unavailable") == 0);
    assert(strcmp(mm_smart_unavailable_label(
                      MM_SMART_REASON_NO_INTERNAL_SSD),
                  "No internal SSD found") == 0);
    assert(strcmp(mm_smart_unavailable_label(
                      MM_SMART_REASON_AMBIGUOUS_INTERNAL),
                  "Multiple internal drives") == 0);
    assert(strcmp(mm_smart_unavailable_label(999), "Unavailable") == 0);

    // Too-short interval is its own proven reason.
    MMDiskIOState state;
    MMDiskIOResult result;
    mm_disk_io_state_init(&state);
    const MMDiskDriverSample sample[] = { { 5, 100, 100 } };
    assert(mm_disk_io_state_update(&state, sample, 1, 10.0, &result));
    const MMDiskDriverSample soon[] = { { 5, 200, 200 } };
    assert(mm_disk_io_state_update(&state, soon, 1, 10.05, &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason ==
           MM_DISK_IO_REASON_INTERVAL_TOO_SHORT);
}

static void test_smart_helpers(void) {
    // Wear remaining, not "health": clamped at both ends.
    assert(mm_smart_wear_remaining_percent(0) == 100);
    assert(mm_smart_wear_remaining_percent(2) == 98);
    assert(mm_smart_wear_remaining_percent(100) == 0);
    assert(mm_smart_wear_remaining_percent(150) == 0);
    assert(mm_smart_wear_remaining_percent(-5) == 100);

    // Status OK requires every condition; each failure alone warns.
    assert(mm_smart_status_ok(0, 100, 10, 2, 0));
    assert(mm_smart_status_ok(0, 10, 10, 99, 0));
    assert(!mm_smart_status_ok(0x01, 100, 10, 2, 0));
    assert(!mm_smart_status_ok(0, 100, 10, 2, 1));
    assert(!mm_smart_status_ok(0, 9, 10, 2, 0));
    assert(!mm_smart_status_ok(0, 100, 10, 100, 0));
    assert(!mm_smart_status_ok(0, 100, 10, 150, 0));

    // 128-bit counters saturate instead of truncating to the low word.
    assert(mm_u128_saturate_u64(42, 0) == 42);
    assert(mm_u128_saturate_u64(0, 1) == UINT64_MAX);
    assert(mm_u128_saturate_u64(UINT64_MAX, 7) == UINT64_MAX);

    // Log validation: ranges, all-zero rejection, temperature validity
    // separate from the 0 C sentinel trap.
    assert(mm_smart_log_is_valid(100, 10, 2, 308, true));
    assert(!mm_smart_log_is_valid(101, 10, 2, 308, true));
    assert(!mm_smart_log_is_valid(100, 101, 2, 308, true));
    assert(!mm_smart_log_is_valid(100, 10, 101, 308, true));
    assert(!mm_smart_log_is_valid(0, 0, 0, 0, false));
    assert(mm_smart_log_is_valid(0, 0, 0, 308, false));
    assert(mm_smart_temperature_is_valid(273));
    assert(!mm_smart_temperature_is_valid(0));
    assert(strcmp(mm_smart_unavailable_label(
                      MM_SMART_REASON_INVALID_DATA),
                  "SMART data invalid") == 0);

    // Kelvin conversion rounds with 273.15.
    assert(mm_nvme_kelvin_to_celsius(273) == 0);
    assert(mm_nvme_kelvin_to_celsius(308) == 35);
    assert(mm_nvme_kelvin_to_celsius(309) == 36);
}

static uint32_t test_fourcc(const char s[4]) {
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8) | (uint32_t)(uint8_t)s[3];
}

static void test_top_processes_cadence_and_identity(void) {
    // Opt-in is strictly scoped to full + CPU detail. Attempts (even
    // failures) throttle for five seconds; a reset is immediately due.
    assert(!mm_top_process_attempt_due(false, false, 5.0, -1.0));
    assert(!mm_top_process_attempt_due(false, true, 5.0, -1.0));
    assert(!mm_top_process_attempt_due(true, false, 5.0, -1.0));
    assert(mm_top_process_attempt_due(true, true, 0.0, -1.0));
    assert(!mm_top_process_attempt_due(true, true, 4.999, 0.0));
    assert(mm_top_process_attempt_due(true, true, 5.0, 0.0));
    assert(mm_top_process_attempt_due(true, true, 10.0, 5.0));
    assert(mm_top_process_attempt_due(true, true, 0.0, 5.0));
    assert(!mm_top_process_attempt_due(true, true, NAN, 0.0));

    MMProcCPUSample prev = {
        .pid = 42, .start_sec = 1000, .start_usec = 10,
        .total_cpu_ticks = 24000000, .sample_uptime = 10.0
    };
    MMProcCPUSample curr = prev;
    curr.sample_uptime = 15.0;
    curr.total_cpu_ticks += 120000000;
    double pct = -1.0;
    // M4: 24M absolute ticks per second (125/3 ns per tick). One CPU
    // fully utilized for five seconds is 100%; >100% is valid for threads.
    assert(mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    assert_near(pct, 100.0, 1e-9);
    curr.total_cpu_ticks += 120000000;
    assert(mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    assert_near(pct, 200.0, 1e-9);
    // Two PIDs can be sampled at different points within scans. Use their
    // actual counter-read intervals (even when one is below scan cadence).
    curr.sample_uptime = 14.5;
    curr.total_cpu_ticks = prev.total_cpu_ticks + 108000000;
    assert(mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    assert_near(pct, 100.0, 1e-9);
    MMProcCPUSample other_prev = prev;
    other_prev.pid = 43;
    other_prev.sample_uptime = 10.2;
    MMProcCPUSample other_curr = other_prev;
    other_curr.sample_uptime = 15.7;
    other_curr.total_cpu_ticks += 132000000;
    assert(mm_proc_cpu_percent(&other_prev, &other_curr, 125, 3, &pct));
    assert_near(pct, 100.0, 1e-9);
    // First sample or no comparable identity can't establish availability.
    assert(!mm_proc_cpu_percent(NULL, &curr, 125, 3, &pct));
    curr.pid++;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.pid = prev.pid;
    curr.start_usec++;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.start_usec = prev.start_usec;
    curr.start_sec++;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.start_sec = 0;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.start_sec = prev.start_sec;
    curr.total_cpu_ticks = prev.total_cpu_ticks - 1;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    // A comparable unchanged counter is a valid 0%, not an error.
    curr = prev;
    curr.sample_uptime = 15.0;
    assert(mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    assert(pct == 0.0);
    // Absurd counter jump beyond every logical core is rejected,
    // not ranked first. Timebase 1:1 means ticks are nanoseconds:
    // 1000 s of CPU inside a 5 s interval.
    curr.total_cpu_ticks = prev.total_cpu_ticks + 1000ULL * 1000000000ULL;
    assert(!mm_proc_cpu_percent(&prev, &curr, 1, 1, &pct));
    curr.sample_uptime = 10.399;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.sample_uptime = 25.001;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.sample_uptime = 9.9;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.sample_uptime = NAN;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    curr.sample_uptime = 15.0;
    prev.sample_uptime = INFINITY;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    prev.sample_uptime = -1.0;
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, &pct));
    prev.sample_uptime = 10.0;
    assert(!mm_proc_cpu_percent(&prev, &curr, 0, 3, &pct));
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 0, &pct));
    assert(!mm_proc_cpu_percent(&prev, &curr, 125, 3, NULL));
}

static void test_top_processes_insert(void) {
    MMTopProcess list[3];
    int count = 0;

    // Invalid/zero/non-finite entries are ignored.
    mm_top_processes_insert(list, &count, 3, 0, "bad", 10.0);
    mm_top_processes_insert(list, &count, 3, 1, "", 10.0);
    mm_top_processes_insert(list, &count, 3, 1, "zero", 0.0);
    mm_top_processes_insert(list, &count, 3, 1, "nan", NAN);
    assert(count == 0);

    // Descending CPU order, ties broken by ascending PID, capped at max_count.
    mm_top_processes_insert(list, &count, 3, 200, "Safari", 12.5);
    mm_top_processes_insert(list, &count, 3, 100, "WindowServer", 25.0);
    mm_top_processes_insert(list, &count, 3, 150, "clang", 12.5);
    mm_top_processes_insert(list, &count, 3, 300, "idle_app", 1.0);
    mm_top_processes_insert(list, &count, 3, 400, "swiftc", 80.0);

    assert(count == 3);
    assert(list[0].pid == 400 && strcmp(list[0].name, "swiftc") == 0);
    assert_near(list[0].cpuPercent, 80.0, 1e-9);
    assert(list[1].pid == 100 && strcmp(list[1].name, "WindowServer") == 0);
    assert(list[2].pid == 150 && strcmp(list[2].name, "clang") == 0);

    // Names longer than the kernel's 31-char pbi_name fit untruncated.
    mm_top_processes_insert(list, &count, 3, 500, "Microsoft Edge Helper (Renderer)", 90.0);
    assert(count == 3);
    assert(list[0].pid == 500 &&
           strcmp(list[0].name, "Microsoft Edge Helper (Renderer)") == 0);
}

static void test_top_mem_processes_insert(void) {
    MMTopMemProcess list[3];
    int count = 0;

    // Invalid/empty/zero-footprint entries are ignored.
    mm_top_mem_processes_insert(list, &count, 3, 0, "bad", 1024);
    mm_top_mem_processes_insert(list, &count, 3, 1, "", 1024);
    mm_top_mem_processes_insert(list, &count, 3, 1, "zero", 0);
    assert(count == 0);

    // Descending footprint order, ties broken by ascending PID, capped at max_count.
    mm_top_mem_processes_insert(list, &count, 3, 200, "Safari", 500000000ULL);
    mm_top_mem_processes_insert(list, &count, 3, 100, "WindowServer", 900000000ULL);
    mm_top_mem_processes_insert(list, &count, 3, 150, "clang", 500000000ULL);
    mm_top_mem_processes_insert(list, &count, 3, 300, "idle_app", 10000000ULL);
    mm_top_mem_processes_insert(list, &count, 3, 400, "swiftc", 1500000000ULL);

    assert(count == 3);
    assert(list[0].pid == 400 && strcmp(list[0].name, "swiftc") == 0);
    assert(list[0].footprintBytes == 1500000000ULL);
    assert(list[0].processCount == 1);
    assert(list[1].pid == 100 && strcmp(list[1].name, "WindowServer") == 0);
    assert(list[1].processCount == 1);
    assert(list[2].pid == 150 && strcmp(list[2].name, "clang") == 0);
    assert(list[2].processCount == 1);

    // Names longer than the kernel's 31-char pbi_name fit untruncated.
    mm_top_mem_processes_insert(list, &count, 3, 500,
                                "Microsoft Edge Helper (Renderer)",
                                2000000000ULL);
    assert(count == 3);
    assert(list[0].pid == 500 &&
           strcmp(list[0].name, "Microsoft Edge Helper (Renderer)") == 0);
    assert(list[0].processCount == 1);

    // Group insertion preserves processCount and clamps <1 to 1.
    mm_top_mem_processes_insert_group(list, &count, 3, 600,
                                      "Microsoft Edge", 3000000000ULL, 10);
    assert(list[0].pid == 600 && list[0].processCount == 10);
    mm_top_mem_processes_insert_group(list, &count, 3, 700,
                                      "Xcode", 4000000000ULL, 0);
    assert(list[0].pid == 700 && list[0].processCount == 1);
}

static void test_process_group_name(void) {
    char out[64];

    // Outermost .app bundle wins over nested helper .app bundles.
    mm_process_group_name(
        "/Applications/Microsoft Edge.app/Contents/Frameworks/Microsoft Edge Framework.framework/Versions/130/Helpers/Microsoft Edge Helper (Renderer).app/Contents/MacOS/Microsoft Edge Helper (Renderer)",
        "fallback", out, sizeof(out));
    assert(strcmp(out, "Microsoft Edge") == 0);

    // Direct app binary.
    mm_process_group_name("/System/Applications/Safari.app/Contents/MacOS/Safari",
                          NULL, out, sizeof(out));
    assert(strcmp(out, "Safari") == 0);

    // Non-.app path prefers fallback_name, otherwise basename.
    mm_process_group_name("/usr/libexec/logd", "logd-custom", out, sizeof(out));
    assert(strcmp(out, "logd-custom") == 0);
    mm_process_group_name("/usr/libexec/logd", NULL, out, sizeof(out));
    assert(strcmp(out, "logd") == 0);
    mm_process_group_name("/usr/local/bin/tool///", "", out, sizeof(out));
    assert(strcmp(out, "tool") == 0);

    // Leading ".app" with empty app name is skipped, falling back safely.
    mm_process_group_name("/tmp/.app/bin/worker", NULL, out, sizeof(out));
    assert(strcmp(out, "worker") == 0);

    // NULL / empty paths handled safely.
    mm_process_group_name(NULL, "WindowServer", out, sizeof(out));
    assert(strcmp(out, "WindowServer") == 0);
    mm_process_group_name(NULL, NULL, out, sizeof(out));
    assert(out[0] == '\0');
    mm_process_group_name("/Applications/Safari.app/Contents/MacOS/Safari",
                          NULL, NULL, 0);
}

static void test_top_mem_groups_add(void) {
    MMTopMemProcess groups[2];
    int count = 0;

    // Invalid/empty/zero-byte entries ignored.
    mm_top_mem_groups_add(groups, &count, 2, 0, "Safari", 1024);
    mm_top_mem_groups_add(groups, &count, 2, 1, "", 1024);
    mm_top_mem_groups_add(groups, &count, 2, 1, "Safari", 0);
    assert(count == 0);

    // Aggregates footprint, increments processCount, keeps minimum PID.
    mm_top_mem_groups_add(groups, &count, 2, 300, "Microsoft Edge", 500ULL);
    mm_top_mem_groups_add(groups, &count, 2, 150, "Microsoft Edge", 700ULL);
    mm_top_mem_groups_add(groups, &count, 2, 200, "Safari", UINT64_MAX - 10ULL);
    mm_top_mem_groups_add(groups, &count, 2, 250, "Safari", 100ULL); // saturates
    // Full group table ignores new distinct groups while still aggregating existing.
    mm_top_mem_groups_add(groups, &count, 2, 400, "Terminal", 999ULL);
    mm_top_mem_groups_add(groups, &count, 2, 180, "Microsoft Edge", 300ULL);

    assert(count == 2);
    assert(strcmp(groups[0].name, "Microsoft Edge") == 0);
    assert(groups[0].pid == 150);
    assert(groups[0].footprintBytes == 1500ULL);
    assert(groups[0].processCount == 3);
    assert(strcmp(groups[1].name, "Safari") == 0);
    assert(groups[1].pid == 200);
    assert(groups[1].footprintBytes == UINT64_MAX);
    assert(groups[1].processCount == 2);
}

static void test_smc_decode_value(void) {
    double out = 0.0;
    // flt : 51.82f little-endian bytes.
    float f = 51.82f;
    uint32_t bits = 0;
    memcpy(&bits, &f, sizeof(bits));
    const uint8_t flt_bytes[4] = {
        (uint8_t)bits, (uint8_t)(bits >> 8),
        (uint8_t)(bits >> 16), (uint8_t)(bits >> 24),
    };
    assert(mm_smc_decode_value(test_fourcc("flt "), flt_bytes, 4, &out));
    assert_near(out, 51.82, 0.01);
    // Negative flt value (-4.5) decodes cleanly as a finite float.
    f = -4.5f;
    memcpy(&bits, &f, sizeof(bits));
    const uint8_t neg_bytes[4] = {
        (uint8_t)bits, (uint8_t)(bits >> 8),
        (uint8_t)(bits >> 16), (uint8_t)(bits >> 24),
    };
    assert(mm_smc_decode_value(test_fourcc("flt "), neg_bytes, 4, &out));
    assert_near(out, -4.5, 1e-9);
    // sp78: (int16)BE16 / 256; 0xFF00 = -1.0, 0x2A80 = 42.5.
    const uint8_t sp_neg[2] = { 0xFF, 0x00 };
    assert(mm_smc_decode_value(test_fourcc("sp78"), sp_neg, 2, &out));
    assert_near(out, -1.0, 1e-9);
    const uint8_t sp_pos[2] = { 0x2A, 0x80 };
    assert(mm_smc_decode_value(test_fourcc("sp78"), sp_pos, 2, &out));
    assert_near(out, 42.5, 1e-9);
    // fpe2 fixed-point regression: BE16 / 4; 1000.0 = 4000 = 0x0FA0.
    const uint8_t fan[2] = { 0x0F, 0xA0 };
    assert(mm_smc_decode_value(test_fourcc("fpe2"), fan, 2, &out));
    assert_near(out, 1000.0, 1e-9);
    const uint8_t ui8_bytes[1] = { 1 };
    assert(mm_smc_decode_value(test_fourcc("ui8 "), ui8_bytes, 1, &out));
    assert_near(out, 1.0, 1e-9);
    // Unknown/short/non-finite payloads are rejected, never guessed.
    assert(!mm_smc_decode_value(test_fourcc("ioft"), flt_bytes, 4, &out));
    assert(!mm_smc_decode_value(test_fourcc("ui32"), flt_bytes, 4, &out));
    assert(!mm_smc_decode_value(test_fourcc("flt "), flt_bytes, 3, &out));
    assert(!mm_smc_decode_value(test_fourcc("sp78"), sp_pos, 1, &out));
    const uint8_t nan_bytes[4] = { 0x00, 0x00, 0xC0, 0x7F };
    assert(!mm_smc_decode_value(test_fourcc("flt "), nan_bytes, 4, &out));
    assert(!mm_smc_decode_value(test_fourcc("flt "), NULL, 4, &out));
}


static void test_ioreport_component_validation(void) {
    bool saw[8] = {false};
    assert(!mm_ioreport_breakdown_complete(saw));
    assert(!mm_ioreport_package_available(saw));
    saw[1] = saw[2] = saw[3] = true;
    // Missing DRAM: partial CLPC must not invent 0 W or block fallback.
    assert(!mm_ioreport_breakdown_complete(saw));
    saw[4] = true;
    assert(mm_ioreport_breakdown_complete(saw));
    saw[2] = false;
    saw[5] = true; // GPU fallback rail completes the set.
    assert(mm_ioreport_breakdown_complete(saw));
    saw[6] = true;
    assert(mm_ioreport_package_available(saw));
    assert(!mm_ioreport_breakdown_complete(NULL));
    assert(!mm_ioreport_package_available(NULL));
}

static void test_network_state(void) {
    // NET_RT_IFLIST2 wire format: large IFINFO2 records interleaved
    // with small address/multicast records. Small non-IFINFO2
    // records are valid and skipped by msglen (PR #25 regression:
    // requiring if_msghdr size for every record failed the whole
    // enumeration). if_msghdr2 is 160 bytes on Darwin.
    assert(mm_network_record_is_valid(468, 180, true, 160));
    assert(mm_network_record_is_valid(288, 68, false, 160));
    assert(mm_network_record_is_valid(220, 40, false, 160));
    assert(mm_network_record_is_valid(180, 180, true, 160));
    assert(mm_network_record_is_valid(20, 20, false, 160));
    assert(!mm_network_record_is_valid(100, 0, false, 160));
    assert(!mm_network_record_is_valid(100, 3, false, 160));
    assert(!mm_network_record_is_valid(100, 101, false, 160));
    assert(!mm_network_record_is_valid(3, 3, false, 160));
    assert(!mm_network_record_is_valid(200, 112, true, 160));

    MMNetworkState state;
    MMNetworkResult result;
    mm_network_state_init(&state);

    const MMNetworkInterfaceSample first[] = {
        { 101, 1000, 2000 },
        { 202, 5000, 6000 },
    };
    assert(mm_network_state_update(&state, first, 2, 100.0, true, &result));
    assert(result.available && !result.rate_available);
    assert(result.unavailable_reason == MM_NETWORK_REASON_BASELINE);
    assert(result.session_in_bytes == 0 && result.session_out_bytes == 0);

    const MMNetworkInterfaceSample second[] = {
        { 101, 3000, 2500 },
        { 202, 9000, 6500 },
    };
    assert(mm_network_state_update(&state, second, 2, 102.0, true, &result));
    assert(result.rate_available);
    assert_near(result.in_bps, 3000.0, 1e-9);
    assert_near(result.out_bps, 500.0, 1e-9);
    assert(result.session_in_bytes == 6000);
    assert(result.session_out_bytes == 1000);

    // Warmup computes a rate without advancing baseline/session.
    const MMNetworkInterfaceSample warmup[] = {
        { 101, 4000, 3000 },
        { 202, 10000, 7000 },
    };
    assert(mm_network_state_update(&state, warmup, 2, 103.0, false,
                                   &result));
    assert(result.rate_available);
    assert_near(result.in_bps, 2000.0, 1e-9);
    assert(result.session_in_bytes == 6000);
    assert(mm_network_state_update(&state, warmup, 2, 104.0, true, &result));
    assert(result.rate_available);
    assert_near(result.in_bps, 1000.0, 1e-9);
    assert(result.session_in_bytes == 8000);

    // Wake/long gap: rate unavailable, session bytes preserved and
    // still accruing across the gap (not dropped, not fake 0 B/s).
    mm_network_state_invalidate_rate(&state);
    const MMNetworkInterfaceSample after_wake[] = {
        { 101, 14000, 13000 },
        { 202, 20000, 17000 },
    };
    assert(mm_network_state_update(&state, after_wake, 2, 500.0, true,
                                   &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason == MM_NETWORK_REASON_BASELINE);
    assert(result.session_in_bytes == 28000);
    assert(result.session_out_bytes == 22000);

    // Interface removal finalizes its segment; set change kills rate.
    const MMNetworkInterfaceSample removed[] = {
        { 101, 15000, 14000 },
    };
    assert(mm_network_state_update(&state, removed, 1, 502.0, true,
                                   &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason ==
           MM_NETWORK_REASON_INTERFACE_SET_CHANGED);
    assert(result.session_in_bytes == 29000);
    assert(result.session_out_bytes == 23000);

    // Counter reset preserves the prior segment per direction.
    const MMNetworkInterfaceSample reset[] = {
        { 101, 100, 15000 },
    };
    assert(mm_network_state_update(&state, reset, 1, 504.0, true, &result));
    assert(!result.rate_available);
    assert(result.unavailable_reason == MM_NETWORK_REASON_COUNTER_RESET);
    assert(result.session_in_bytes == 29000);
    assert(result.session_out_bytes == 24000);

    // Invalid identity/duplicate sets are enumeration failures and do
    // not mutate session state.
    const MMNetworkInterfaceSample duplicate[] = {
        { 101, 200, 16000 },
        { 101, 300, 17000 },
    };
    assert(!mm_network_state_update(&state, duplicate, 2, 506.0, true,
                                    &result));
    assert(result.unavailable_reason ==
           MM_NETWORK_REASON_ENUMERATION_FAILED);
    const MMNetworkInterfaceSample recovered[] = {
        { 101, 1100, 17000 },
    };
    assert(mm_network_state_update(&state, recovered, 1, 508.0, true,
                                   &result));
    assert(!result.rate_available); // baseline after failure
    assert(result.session_in_bytes == 30000);
    assert(strcmp(mm_network_unavailable_label(
                      MM_NETWORK_REASON_COUNTER_RESET),
                  "counter reset") == 0);
}

static void test_status_refresh_due(void) {
    MMStatusRefresh refresh = mm_status_refresh_due(false, false, true, 100, 100);
    assert(!refresh.networkAttempted && !refresh.diskAttempted);

    refresh = mm_status_refresh_due(true, false, false, 14.999, 29.999);
    assert(!refresh.networkAttempted && !refresh.diskAttempted);
    refresh = mm_status_refresh_due(true, false, false, 15, 29.999);
    assert(refresh.networkAttempted && !refresh.diskAttempted);
    refresh = mm_status_refresh_due(true, false, false, 1, 30);
    assert(!refresh.networkAttempted && refresh.diskAttempted);
    refresh = mm_status_refresh_due(true, false, true, 3.999, 1);
    assert(!refresh.networkAttempted && !refresh.diskAttempted);
    refresh = mm_status_refresh_due(true, false, true, 4, 1);
    assert(refresh.networkAttempted && !refresh.diskAttempted);

    // A scheduled background status read is not blocked by timer leeway.
    refresh = mm_status_refresh_due(false, true, false, 14, 29.9);
    assert(refresh.networkAttempted && refresh.diskAttempted);
    refresh = mm_status_refresh_due(true, true, false, 0, 0);
    assert(refresh.networkAttempted && refresh.diskAttempted);
}

static void test_sample_midpoint(void) {
    assert(fabs(mm_sample_midpoint(100.0, 100.2) - 100.1) < 1e-9);
    assert(mm_sample_midpoint(0.0, 0.0) == 0.0);
    assert(isnan(mm_sample_midpoint(2.0, 1.0)));
    assert(isnan(mm_sample_midpoint(NAN, 1.0)));
    assert(isnan(mm_sample_midpoint(0.0, INFINITY)));
    assert(isnan(mm_sample_midpoint(-1.0, 0.0)));
    // Counter intervals must follow acquisition, not timer dispatch.
    double before = mm_sample_midpoint(10.1, 10.3);
    double after = mm_sample_midpoint(12.9, 13.1);
    assert(fabs(after - before - 2.8) < 1e-9);
}

int main(void) {
    test_sample_midpoint();
    test_energy_unit_scale();
    test_ioreport_channel_kind();
    test_clpc_m4_energy_ids();
    test_soc_power_plausibility();
    test_power_presentation();
    test_power_history_state();
    test_setup_retry_state();
    test_interface_type_cache();
    test_status_refresh_due();
    test_history_push();
    test_formatters_and_labels();
    test_speed_test_throughput();
    test_clamp();
    test_edge_cases();
    test_extracted_formatters();
    test_disk_io_state();
    test_disk_io_state_invalid();
    test_ux_timing_and_reason_labels();
    test_smart_helpers();
    test_top_processes_cadence_and_identity();
    test_top_processes_insert();
    test_top_mem_processes_insert();
    test_process_group_name();
    test_top_mem_groups_add();
    test_smc_decode_value();
    test_ioreport_component_validation();
    test_network_state();
    printf("All MiniMonitor CoreHelpers unit tests passed.\n");
    return 0;
}
