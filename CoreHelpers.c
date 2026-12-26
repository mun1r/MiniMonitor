#include "SystemMonitor.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

MMStatusRefresh mm_status_refresh_due(bool full_mode, bool force_status,
                                     bool missing_ipv4, double ip_age,
                                     double disk_age) {
    MMStatusRefresh refresh = {
        force_status || (full_mode && ip_age >= (missing_ipv4 ? 4.0 : 15.0)),
        force_status || (full_mode && disk_age >= 30.0)
    };
    return refresh;
}

double mm_clamp(double v, double lo, double hi) {
    if (isnan(v)) return lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

bool mm_elapsed_within_window(double start_seconds, double now_seconds,
                              double window_seconds) {
    if (!isfinite(start_seconds) || !isfinite(now_seconds) ||
        !isfinite(window_seconds) || window_seconds < 0.0) {
        return false;
    }
    double age = now_seconds - start_seconds;
    // A small negative age is a clock adjustment (treat as just-now);
    // a large one means the timestamps cannot be trusted as recent.
    return age >= -300.0 && age <= window_seconds;
}

void mm_format_age(double age_seconds, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(age_seconds) || age_seconds < 45.0) {
        // Negative/invalid ages read as just-now; expiry is enforced
        // separately by mm_elapsed_within_window.
        snprintf(buf, len, "just now");
    } else if (age_seconds < 3600.0) {
        long minutes = lround(age_seconds / 60.0);
        if (minutes < 1) minutes = 1;
        snprintf(buf, len, "%ld min ago", minutes);
    } else {
        // Cap before lround so absurd input cannot overflow long.
        if (age_seconds > 1.0e12) age_seconds = 1.0e12;
        long hours = lround(age_seconds / 3600.0);
        if (hours < 1) hours = 1;
        snprintf(buf, len, "%ld h ago", hours);
    }
}

void mm_history_push(double *arr, int *count, double value) {
    if (!arr || !count) return;
    if (*count < 0) *count = 0;
    if (*count > MM_HISTORY_LEN) *count = MM_HISTORY_LEN;
    if (*count < MM_HISTORY_LEN) {
        arr[(*count)++] = value;
    } else {
        memmove(arr, arr + 1, (MM_HISTORY_LEN - 1) * sizeof(double));
        arr[MM_HISTORY_LEN - 1] = value;
    }
}

static bool mm_has_suffix(const char *s, const char *suffix) {
    size_t sl = strlen(s), xl = strlen(suffix);
    return sl >= xl && strcmp(s + sl - xl, suffix) == 0;
}

// Joules per unit for an Energy Model channel. Units differ per channel
// (GPU Energy reports nJ, CPU/ANE/DRAM report mJ), so the channel's own
// unit label decides. An absent/unknown label returns -1: guessing mJ
// could be off by orders of magnitude, so the sample is rejected.
double mm_energy_unit_scale(const char *unit) {
    if (!unit || unit[0] == '\0') return -1.0;
    if (strcmp(unit, "J") == 0) return 1.0;
    if (strcmp(unit, "mJ") == 0) return 1e-3;
    if (strcmp(unit, "nJ") == 0) return 1e-9;
    if (strcmp(unit, "uJ") == 0 || strcmp(unit, "\xC2\xB5J") == 0 ||
        strcmp(unit, "\xCE\xBCJ") == 0) {
        return 1e-6;
    }
    return -1.0;
}

bool mm_ioreport_breakdown_complete(const bool saw[8]) {
    if (!saw) return false;
    return saw[1] && (saw[2] || saw[5]) && saw[3] && saw[4];
}

bool mm_ioreport_package_available(const bool saw[8]) {
    return saw != NULL && saw[6];
}

// 0 = ignore, 1 = CPU, 2 = GPU Energy, 3 = ANE, 4 = DRAM, 5 = GPU fallback,
// 6 = package total, 7 = DCS (memory controller; part of package, not a
// displayed component). "GPU SRAM" deliberately stays unmapped: it is a
// sub-rail of GPU, so summing it would double-count.
int mm_ioreport_channel_kind(const char *name) {
    if (!name || name[0] == '\0') return 0;
    if (mm_has_suffix(name, "CPU Energy")) return 1;
    if (strcmp(name, "GPU Energy") == 0) return 2;
    if (strcmp(name, "Package Energy") == 0) return 6;
    if (strncmp(name, "ANE", 3) == 0) return 3;
    if (strncmp(name, "DRAM", 4) == 0) return 4;
    if (strcmp(name, "DCS") == 0) return 7;
    if (strcmp(name, "GPU") == 0) return 5;
    return 0;
}

// macOS 27 gates IOReport "Energy Model" refresh behind the private
// com.apple.private.pmgr.nrg.reporting entitlement: unentitled readers
// (root included) see the mJ rails frozen at 0 while the nJ "GPU Energy"
// rail stays live. Measured on this Mac mini M4 (macOS 27.3): CPU 99% and
// SMC system power 13.4 W, yet CPU/ANE/DRAM read exactly 0.00 W. The live
// rootless source is the AppleCLPC driver's hidden aggregate energy
// reports, addressed by opaque IDs. The T8132 (standard M4) IDs and table
// indices below are the protocol facts published by macmon's CLPC
// discovery (macmon, Copyright (c) 2024 vladkens, MIT License,
// https://github.com/vladkens/macmon, docs/clpc-discovery.md
// and src/clpc.rs, generated from macOS 27.2 firmware; IDs unchanged across
// 27.0-27.2.1). Only this machine's driver is mapped; anything else stays
// unavailable rather than guessing another chip's counters.
bool mm_clpc_m4_energy_ids(const char *bundle_id, int os_major,
                           uint64_t out_ids[6]) {
    if (!bundle_id || !out_ids || os_major != 27) return false;
    if (strcmp(bundle_id, "com.apple.driver.AppleT8132CLPC") != 0) return false;
    // Full report ID = (table index << 32) | low identifier; all nJ.
    static const struct { uint32_t index; uint32_t key; } kReports[6] = {
        { 16, 0x4a854d94u }, // CPU
        { 25, 0x3b3e3b79u }, // GPU
        { 24, 0x1ff4a9ecu }, // ANE
        { 26, 0x9a44d225u }, // DRAM
        { 27, 0x0d8002b6u }, // DCS
        {  9, 0x6ab990d0u }, // package
    };
    for (int i = 0; i < 6; i++) {
        out_ids[i] = ((uint64_t)kReports[i].index << 32) | kReports[i].key;
    }
    return true;
}

bool mm_soc_power_sample_is_plausible(double cpu_w, double gpu_w,
                                      double ane_w, double dram_w,
                                      double package_w, bool has_package,
                                      double elapsed_seconds) {
    if (!isfinite(elapsed_seconds) || elapsed_seconds < 0.5 ||
        elapsed_seconds > 60.0) {
        return false;
    }
    const double rails[4] = { cpu_w, gpu_w, ane_w, dram_w };
    for (int i = 0; i < 4; i++) {
        // 65 W per rail is already at this Mac mini's published
        // maximum wall draw; a larger SoC rail is a frozen counter's
        // catch-up jump divided by one sample interval, not a reading.
        if (!isfinite(rails[i]) || rails[i] < 0.0 || rails[i] > 65.0) {
            return false;
        }
    }
    // An awake CPU and DRAM always draw measurable power. Exactly-zero
    // CPU/DRAM beside a live GPU rail is the macOS 27 frozen-Energy-Model
    // signature, not consumption. ANE and GPU may legitimately sit at 0.
    if (cpu_w <= 0.01 || dram_w <= 0.01) return false;
    double component_sum = cpu_w + gpu_w + ane_w + dram_w;
    if (has_package) {
        // Package is bounded by the same wall-draw ceiling (80 W leaves
        // generous headroom over the published 65 W maximum) and, when
        // components are known, by a generous multiple of their sum:
        // DCS/media/fabric explain some excess, not an order of
        // magnitude.
        if (!isfinite(package_w) || package_w <= 0.01 || package_w > 80.0) {
            return false;
        }
        double tolerance = component_sum * 0.05;
        if (tolerance < 0.05) tolerance = 0.05;
        if (package_w + tolerance < component_sum) return false;
        if (component_sum > 0.01 &&
            package_w > component_sum * 2.0 + 10.0) {
            return false;
        }
    } else if (component_sum <= 0.01 || component_sum > 80.0) {
        return false;
    }
    return true;
}

static bool mm_power_value_is_valid(bool has_value, double watts) {
    return has_value && isfinite(watts) && watts > 0.0;
}

MMPowerPresentation mm_power_presentation(bool has_smc_system_power,
                                          double smc_system_power_w,
                                          bool has_soc_power,
                                          double soc_power_w) {
    MMPowerPresentation presentation = {
        .available = false,
        .source = MM_POWER_SOURCE_NONE,
        .watts = 0.0,
    };
    if (mm_power_value_is_valid(has_smc_system_power, smc_system_power_w)) {
        presentation.available = true;
        presentation.source = MM_POWER_SOURCE_SYSTEM_SMC;
        presentation.watts = smc_system_power_w;
    } else if (mm_power_value_is_valid(has_soc_power, soc_power_w)) {
        presentation.available = true;
        presentation.source = MM_POWER_SOURCE_SOC_IOREPORT;
        presentation.watts = soc_power_w;
    }
    return presentation;
}

const char *mm_power_source_label(int source) {
    switch (source) {
        case MM_POWER_SOURCE_SYSTEM_SMC:   return "System";
        case MM_POWER_SOURCE_SOC_IOREPORT: return "SoC";
        default:                           return "Power";
    }
}

const char *mm_power_history_label(int source) {
    switch (source) {
        case MM_POWER_SOURCE_SYSTEM_SMC:
            return "History \xC2\xB7 System \xC2\xB7 ~5\xE2\x80\x93" "6 min";
        case MM_POWER_SOURCE_SOC_IOREPORT:
            return "History \xC2\xB7 SoC package \xC2\xB7 ~5\xE2\x80\x93" "6 min";
        default:
            return "History \xC2\xB7 unavailable";
    }
}

const char *mm_adapter_power_label(bool has_adapter_power) {
    return has_adapter_power ? "Plugged in" : "Power unavailable";
}

void mm_power_history_state_init(MMPowerHistoryState *state) {
    if (!state) return;
    state->source = MM_POWER_SOURCE_NONE;
    state->consecutive_failures = 0;
}

void mm_power_history_state_reset(MMPowerHistoryState *state) {
    mm_power_history_state_init(state);
}

MMPowerHistoryDecision mm_power_history_state_update(
    MMPowerHistoryState *state, bool power_updated,
    bool has_smc_system_power, double smc_system_power_w,
    bool has_soc_power, double soc_power_w) {
    MMPowerHistoryDecision decision = {
        .push_point = false,
        .clear_history = false,
        .relocked = false,
        .source = state ? state->source : MM_POWER_SOURCE_NONE,
        .value = NAN,
    };
    if (!state || !power_updated) return decision;
    if (state->source != MM_POWER_SOURCE_NONE &&
        state->source != MM_POWER_SOURCE_SYSTEM_SMC &&
        state->source != MM_POWER_SOURCE_SOC_IOREPORT) {
        mm_power_history_state_reset(state);
    }
    if (state->consecutive_failures < 0) state->consecutive_failures = 0;

    bool smc_valid = mm_power_value_is_valid(has_smc_system_power,
                                             smc_system_power_w);
    bool soc_valid = mm_power_value_is_valid(has_soc_power, soc_power_w);

    if (state->source == MM_POWER_SOURCE_NONE) {
        // First lock prefers SMC, matching the headline presentation.
        // With neither source available, record a gap at the power
        // cadence so elapsed unavailable time stays visible.
        decision.push_point = true;
        if (smc_valid) {
            state->source = MM_POWER_SOURCE_SYSTEM_SMC;
            decision.value = smc_system_power_w;
        } else if (soc_valid) {
            state->source = MM_POWER_SOURCE_SOC_IOREPORT;
            decision.value = soc_power_w;
        }
        state->consecutive_failures = 0;
        decision.source = state->source;
        return decision;
    }

    bool locked_valid = state->source == MM_POWER_SOURCE_SYSTEM_SMC
        ? smc_valid : soc_valid;
    if (locked_valid) {
        state->consecutive_failures = 0;
        decision.push_point = true;
        decision.source = state->source;
        decision.value = state->source == MM_POWER_SOURCE_SYSTEM_SMC
            ? smc_system_power_w : soc_power_w;
        return decision;
    }

    // Locked source failed at a real update opportunity: gap, never a
    // stale repeat or fabricated 0. Relock only after the bounded
    // number of consecutive failures and only to a live other source.
    state->consecutive_failures++;
    bool other_valid = state->source == MM_POWER_SOURCE_SYSTEM_SMC
        ? soc_valid : smc_valid;
    decision.push_point = true;
    if (other_valid &&
        state->consecutive_failures >= MM_POWER_HISTORY_RELOCK_FAILURES) {
        state->source = state->source == MM_POWER_SOURCE_SYSTEM_SMC
            ? MM_POWER_SOURCE_SOC_IOREPORT : MM_POWER_SOURCE_SYSTEM_SMC;
        state->consecutive_failures = 0;
        decision.clear_history = true;
        decision.relocked = true;
        decision.source = state->source;
        decision.value = state->source == MM_POWER_SOURCE_SYSTEM_SMC
            ? smc_system_power_w : soc_power_w;
    } else {
        decision.source = state->source;
        decision.value = NAN;
    }
    return decision;
}

void mm_setup_retry_state_init(MMSetupRetryState *state) {
    if (!state) return;
    state->consecutive_failures = 0;
    state->next_attempt_uptime = 0.0;
}

double mm_setup_retry_delay_seconds(int consecutive_failures) {
    if (consecutive_failures <= 0) return 0.0;
    // 10, 20, 40, 80, 160, then capped at 300 s: prompt recovery from
    // a transient launch/wake failure without churning expensive setup
    // (SMC key enumeration, IOReport subscription) every sampler tick
    // when a subsystem is permanently unavailable.
    double delay = 10.0;
    for (int i = 1; i < consecutive_failures && delay < 300.0; i++) {
        delay *= 2.0;
    }
    return delay > 300.0 ? 300.0 : delay;
}

bool mm_setup_retry_due(const MMSetupRetryState *state, double now_uptime) {
    if (!state || !isfinite(now_uptime)) return false;
    return now_uptime >= state->next_attempt_uptime;
}

double mm_setup_retry_record_failure(MMSetupRetryState *state,
                                     double now_uptime) {
    if (!state || !isfinite(now_uptime)) return 0.0;
    if (state->consecutive_failures < 0) state->consecutive_failures = 0;
    if (state->consecutive_failures < 1000000) {
        state->consecutive_failures++;
    }
    double delay = mm_setup_retry_delay_seconds(state->consecutive_failures);
    state->next_attempt_uptime = now_uptime + delay;
    return delay;
}

void mm_setup_retry_record_success(MMSetupRetryState *state) {
    mm_setup_retry_state_init(state);
}

void mm_setup_retry_force_due(MMSetupRetryState *state) {
    if (!state) return;
    if (state->consecutive_failures < 0) state->consecutive_failures = 0;
    state->next_attempt_uptime = 0.0;
}

void mm_interface_type_cache_init(MMInterfaceTypeCache *cache) {
    if (!cache) return;
    memset(cache, 0, sizeof(*cache));
}

void mm_interface_type_cache_invalidate(MMInterfaceTypeCache *cache) {
    mm_interface_type_cache_init(cache);
}

bool mm_interface_type_cache_lookup(MMInterfaceTypeCache *cache,
                                    const char *bsd_name, double now_uptime,
                                    MMNetInterfaceType *out_type) {
    if (out_type) *out_type = MM_INTERFACE_TYPE_UNKNOWN;
    if (!cache || !bsd_name || bsd_name[0] == '\0' ||
        !isfinite(now_uptime)) {
        return false;
    }
    for (int i = 0; i < MM_INTERFACE_TYPE_CACHE_SIZE; i++) {
        MMInterfaceTypeCacheEntry *entry = &cache->entries[i];
        if (entry->type == MM_INTERFACE_TYPE_UNKNOWN ||
            strcmp(entry->name, bsd_name) != 0) {
            continue;
        }
        if (now_uptime >= entry->expires_uptime) {
            memset(entry, 0, sizeof(*entry));
            return false;
        }
        if (out_type) *out_type = (MMNetInterfaceType)entry->type;
        return true;
    }
    return false;
}

void mm_interface_type_cache_store(MMInterfaceTypeCache *cache,
                                   const char *bsd_name,
                                   MMNetInterfaceType type,
                                   bool authoritative, double now_uptime) {
    if (!cache || !bsd_name || bsd_name[0] == '\0' ||
        type == MM_INTERFACE_TYPE_UNKNOWN || !isfinite(now_uptime)) {
        return;
    }
    // "Other" is never trusted for long, even from SystemConfiguration:
    // it is exactly the classification a not-yet-registered adapter
    // would get, and it must not lock out Ethernet detection.
    bool positive = authoritative && type != MM_INTERFACE_TYPE_OTHER;
    double ttl = positive ? MM_INTERFACE_TYPE_POSITIVE_TTL_SECONDS
                          : MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS;
    MMInterfaceTypeCacheEntry *slot = NULL;
    for (int i = 0; i < MM_INTERFACE_TYPE_CACHE_SIZE; i++) {
        if (cache->entries[i].type != MM_INTERFACE_TYPE_UNKNOWN &&
            strcmp(cache->entries[i].name, bsd_name) == 0) {
            slot = &cache->entries[i];
            break;
        }
    }
    if (!slot) {
        // Prefer an empty or expired slot; only evict a live entry
        // when the cache is genuinely full, and then the one expiring
        // soonest (short-TTL "Other" entries go before authoritative
        // Ethernet/Wi-Fi/cellular ones). Round-robin eviction of live
        // entries is what made >8 interfaces thrash the cache.
        MMInterfaceTypeCacheEntry *victim = NULL;
        for (int i = 0; i < MM_INTERFACE_TYPE_CACHE_SIZE; i++) {
            MMInterfaceTypeCacheEntry *entry = &cache->entries[i];
            if (entry->type == MM_INTERFACE_TYPE_UNKNOWN ||
                now_uptime >= entry->expires_uptime) {
                slot = entry;
                break;
            }
            if (!victim || entry->expires_uptime < victim->expires_uptime) {
                victim = entry;
            }
        }
        if (!slot) slot = victim;
    }
    memset(slot, 0, sizeof(*slot));
    strncpy(slot->name, bsd_name, sizeof(slot->name) - 1);
    slot->name[sizeof(slot->name) - 1] = '\0';
    slot->type = (int)type;
    slot->authoritative = authoritative;
    slot->expires_uptime = now_uptime + ttl;
}

bool mm_interface_name_check_due(double last_checked_uptime,
                                 double now_uptime) {
    if (!isfinite(last_checked_uptime) || !isfinite(now_uptime)) return true;
    // A backwards step (should not happen on the uptime clock) also
    // revalidates rather than trusting a name from the future.
    return now_uptime < last_checked_uptime ||
           now_uptime - last_checked_uptime >=
               MM_INTERFACE_NAME_CHECK_INTERVAL_SECONDS;
}

void mm_format_rate(double bps, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(bps) || bps < 0.0) bps = 0.0;
    // Rounding-aware thresholds: 1023.6 B/s must not print "1024 B/s".
    if (bps >= 1048576.0 * 0.95) {
        snprintf(buf, len, "%.1f MB/s", bps / 1048576.0);
    } else if (bps >= 1023.5) {
        snprintf(buf, len, "%.0f KB/s", bps / 1024.0);
    } else {
        snprintf(buf, len, "%.0f B/s", bps);
    }
}

bool mm_speed_test_throughputs_valid(double download_bps, double upload_bps) {
    // 1 Tbit/s is orders of magnitude beyond this Mac mini's Ethernet or
    // Wi-Fi; larger JSON numbers are corrupt output, not a measurement,
    // and rejecting them also keeps the formatter's output bounded.
    const double max_bps = 1.0e12;
    return isfinite(download_bps) && isfinite(upload_bps) &&
           download_bps >= 0.0 && upload_bps >= 0.0 &&
           download_bps <= max_bps && upload_bps <= max_bps &&
           (download_bps > 0.0 || upload_bps > 0.0);
}

void mm_format_mbps_value(double bits_per_second, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(bits_per_second) || bits_per_second < 0.0 ||
        bits_per_second > 1.0e12) {
        snprintf(buf, len, "--");
        return;
    }
    double mbps = bits_per_second / 1.0e6;
    if (mbps > 0.0 && mbps < 0.005) {
        snprintf(buf, len, "<0.01");
    } else if (mbps < 0.995) {
        snprintf(buf, len, "%.2f", mbps);
    } else if (mbps < 9.95) {
        snprintf(buf, len, "%.1f", mbps);
    } else {
        snprintf(buf, len, "%.0f", mbps);
    }
}

void mm_format_bytes(uint64_t bytes, char *buf, size_t len) {
    if (!buf || len == 0) return;
    // Decimal (1000-based) throughout, matching Apple's file-size
    // convention (Finder / ByteCountFormatter) and the decimal GB
    // used for storage capacity. Session disk/network totals are
    // file-like quantities, not memory sizes. Promotion thresholds
    // sit at each tier's rounding boundary so a value never prints
    // as "1000 KB" / "1000.0 MB" / "1000.00 GB". (NVMe TBW stays
    // decimal via mm_nvme_data_units_to_tb, a spec-defined path.)
    double b = (double)bytes;
    if (b >= 999995000000.0) {
        snprintf(buf, len, "%.2f TB", b / 1e12);
    } else if (b >= 999950000.0) {
        snprintf(buf, len, "%.2f GB", b / 1e9);
    } else if (b >= 999500.0) {
        snprintf(buf, len, "%.1f MB", b / 1e6);
    } else if (b >= 1000.0) {
        snprintf(buf, len, "%.0f KB", b / 1000.0);
    } else {
        snprintf(buf, len, "%llu B", (unsigned long long)bytes);
    }
}

void mm_format_uptime(double seconds, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(seconds) || seconds < 0.0) seconds = 0.0;
    // Cap far beyond any real uptime so the minute count cannot overflow.
    if (seconds > 1.0e12) seconds = 1.0e12;
    uint64_t total_minutes = (uint64_t)(seconds / 60.0);
    uint64_t days = total_minutes / (24 * 60);
    uint64_t hours = (total_minutes % (24 * 60)) / 60;
    uint64_t minutes = total_minutes % 60;
    if (days > 0) {
        snprintf(buf, len, "%llud %lluh %llum",
                 (unsigned long long)days, (unsigned long long)hours,
                 (unsigned long long)minutes);
    } else if (hours > 0) {
        snprintf(buf, len, "%lluh %llum",
                 (unsigned long long)hours, (unsigned long long)minutes);
    } else {
        snprintf(buf, len, "%llum", (unsigned long long)minutes);
    }
}

void mm_format_link_speed(double bits_per_second, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(bits_per_second) || bits_per_second <= 0.0) {
        snprintf(buf, len, "-");
    } else if (bits_per_second >= 1.0e9) {
        double gbps = bits_per_second / 1.0e9;
        if (gbps == floor(gbps)) {
            snprintf(buf, len, "%.0f Gbps", gbps);
        } else {
            snprintf(buf, len, "%.1f Gbps", gbps);
        }
    } else if (bits_per_second >= 1.0e6) {
        snprintf(buf, len, "%.0f Mbps", bits_per_second / 1.0e6);
    } else if (bits_per_second >= 1.0e3) {
        snprintf(buf, len, "%.0f Kbps", bits_per_second / 1.0e3);
    } else {
        snprintf(buf, len, "%.0f bps", bits_per_second);
    }
}

// ProcessInfo.ThermalState raw values: nominal 0, fair 1,
// serious 2, critical 3. Unknown future values read as Unknown.
const char *mm_thermal_state_label(int raw_state) {
    switch (raw_state) {
        case 0:  return "Nominal";
        case 1:  return "Fair";
        case 2:  return "Serious";
        case 3:  return "Critical";
        default: return "Unknown";
    }
}

// NVMe spec: 1 data unit = 1000 * 512 bytes = 512,000 bytes.
double mm_nvme_data_units_to_tb(uint64_t lo, uint64_t hi) {
    double units = (double)lo + (double)hi * 18446744073709551616.0;
    return (units * 512000.0) / 1e12;
}

uint64_t mm_u128_saturate_u64(uint64_t lo, uint64_t hi) {
    return hi != 0 ? UINT64_MAX : lo;
}

int mm_smart_wear_remaining_percent(int percentage_used) {
    if (percentage_used < 0) percentage_used = 0;
    if (percentage_used > 100) percentage_used = 100;
    return 100 - percentage_used;
}

bool mm_smart_status_ok(int critical_warning, int available_spare_percent,
                        int available_spare_threshold_percent,
                        int percentage_used, uint64_t media_errors) {
    return critical_warning == 0 && media_errors == 0 &&
           available_spare_percent >= available_spare_threshold_percent &&
           percentage_used < 100;
}

bool mm_smart_temperature_is_valid(int temperature_kelvin) {
    // NVMe composite temperature in Kelvin; 0 K means "not reported".
    return temperature_kelvin > 200 && temperature_kelvin < 450;
}

bool mm_smart_log_is_valid(int available_spare_percent,
                           int available_spare_threshold_percent,
                           int percentage_used, int temperature_kelvin,
                           bool any_counter_nonzero) {
    if (available_spare_percent < 0 || available_spare_percent > 100 ||
        available_spare_threshold_percent < 0 ||
        available_spare_threshold_percent > 100 ||
        percentage_used < 0 || percentage_used > 100) {
        return false;
    }
    // An all-zero log (no temperature, no counters, spare/threshold/
    // used all zero) is a failed/empty read, not a healthy drive.
    if (!any_counter_nonzero &&
        !mm_smart_temperature_is_valid(temperature_kelvin) &&
        available_spare_percent == 0 &&
        available_spare_threshold_percent == 0 && percentage_used == 0) {
        return false;
    }
    return true;
}

int mm_nvme_kelvin_to_celsius(int kelvin) {
    return (int)lround((double)kelvin - 273.15);
}

// MARK: - Per-driver disk I/O state

static uint64_t mm_saturating_add_u64(uint64_t a, uint64_t b) {
    return (UINT64_MAX - a < b) ? UINT64_MAX : a + b;
}

const char *mm_disk_io_unavailable_label(int reason) {
    switch (reason) {
        case MM_DISK_IO_REASON_BASELINE: return "new baseline";
        case MM_DISK_IO_REASON_DRIVER_SET_CHANGED: return "drive set changed";
        case MM_DISK_IO_REASON_COUNTER_RESET: return "counter reset";
        case MM_DISK_IO_REASON_INTERVAL_TOO_SHORT: return "sample too soon";
        case MM_DISK_IO_REASON_INTERVAL_TOO_LONG: return "sample gap too long";
        case MM_DISK_IO_REASON_ENUMERATION_FAILED: return "drive scan failed";
        case MM_DISK_IO_REASON_NONE:
        default: return "unavailable";
    }
}

const char *mm_smart_unavailable_label(int reason) {
    switch (reason) {
        case MM_SMART_REASON_NOT_CHECKED: return "Not checked yet";
        case MM_SMART_REASON_SEARCH_FAILED: return "SSD search failed";
        case MM_SMART_REASON_NO_INTERNAL_SSD: return "No internal SSD found";
        case MM_SMART_REASON_AMBIGUOUS_INTERNAL: return "Multiple internal drives";
        case MM_SMART_REASON_READ_FAILED: return "SMART read failed";
        case MM_SMART_REASON_INVALID_DATA: return "SMART data invalid";
        case MM_SMART_REASON_NONE:
        default: return "Unavailable";
    }
}


// MARK: - Per-interface network counter state

const char *mm_network_unavailable_label(int reason) {
    switch (reason) {
        case MM_NETWORK_REASON_BASELINE: return "new baseline";
        case MM_NETWORK_REASON_INTERFACE_SET_CHANGED:
            return "interface set changed";
        case MM_NETWORK_REASON_COUNTER_RESET: return "counter reset";
        case MM_NETWORK_REASON_INTERVAL_TOO_SHORT: return "sample too soon";
        case MM_NETWORK_REASON_INTERVAL_TOO_LONG: return "sample gap too long";
        case MM_NETWORK_REASON_ENUMERATION_FAILED: return "counter scan failed";
        case MM_NETWORK_REASON_NO_INTERFACE: return "no active interface";
        case MM_NETWORK_REASON_NONE:
        default: return "unavailable";
    }
}

void mm_network_state_init(MMNetworkState *state) {
    if (!state) return;
    memset(state, 0, sizeof(*state));
    state->rate_unavailable_reason = MM_NETWORK_REASON_BASELINE;
}

void mm_network_state_invalidate_rate(MMNetworkState *state) {
    if (!state) return;
    state->has_rate_baseline = false;
    state->rate_unavailable_reason = MM_NETWORK_REASON_BASELINE;
}

static MMNetworkInterfaceState *mm_network_find_interface(
    MMNetworkState *state, uint64_t identity) {
    for (int i = 0; i < state->interface_count; i++) {
        if (state->interfaces[i].identity == identity) {
            return &state->interfaces[i];
        }
    }
    return NULL;
}

bool mm_network_state_update(MMNetworkState *state,
                             const MMNetworkInterfaceSample *samples,
                             int sample_count, double now_uptime,
                             bool commit, MMNetworkResult *out_result) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!state || !samples || !out_result || !isfinite(now_uptime) ||
        sample_count < 1 || sample_count > MM_MAX_NETWORK_INTERFACES) {
        if (out_result) {
            out_result->unavailable_reason =
                MM_NETWORK_REASON_ENUMERATION_FAILED;
        }
        if (commit) mm_network_state_invalidate_rate(state);
        return false;
    }
    for (int i = 0; i < sample_count; i++) {
        if (samples[i].identity == 0) {
            out_result->unavailable_reason =
                MM_NETWORK_REASON_ENUMERATION_FAILED;
            if (commit) mm_network_state_invalidate_rate(state);
            return false;
        }
        for (int j = i + 1; j < sample_count; j++) {
            if (samples[i].identity == samples[j].identity) {
                out_result->unavailable_reason =
                    MM_NETWORK_REASON_ENUMERATION_FAILED;
                if (commit) mm_network_state_invalidate_rate(state);
                return false;
            }
        }
    }

    // Warmup (commit=false) computes against a copy so the baseline
    // and session totals only advance on the timer sample.
    MMNetworkState work = *state;
    bool had_rate_baseline = work.has_rate_baseline;
    int baseline_reason = work.rate_unavailable_reason;
    bool set_changed = (sample_count != work.interface_count);
    bool counter_reset = false;
    uint64_t rate_delta_in = 0;
    uint64_t rate_delta_out = 0;

    int i = 0;
    while (i < work.interface_count) {
        MMNetworkInterfaceState *iface = &work.interfaces[i];
        bool still_present = false;
        for (int s = 0; s < sample_count; s++) {
            if (samples[s].identity == iface->identity) {
                still_present = true;
                break;
            }
        }
        if (still_present) {
            i++;
            continue;
        }
        set_changed = true;
        if (iface->prev_in >= iface->session_base_in) {
            work.finalized_in_bytes = mm_saturating_add_u64(
                work.finalized_in_bytes,
                iface->prev_in - iface->session_base_in);
        }
        if (iface->prev_out >= iface->session_base_out) {
            work.finalized_out_bytes = mm_saturating_add_u64(
                work.finalized_out_bytes,
                iface->prev_out - iface->session_base_out);
        }
        work.interface_count--;
        work.interfaces[i] = work.interfaces[work.interface_count];
        memset(&work.interfaces[work.interface_count], 0,
               sizeof(work.interfaces[work.interface_count]));
    }

    for (int s = 0; s < sample_count; s++) {
        const MMNetworkInterfaceSample *sample = &samples[s];
        MMNetworkInterfaceState *iface =
            mm_network_find_interface(&work, sample->identity);
        if (!iface) {
            set_changed = true;
            iface = &work.interfaces[work.interface_count++];
            iface->identity = sample->identity;
            iface->session_base_in = sample->in_bytes;
            iface->session_base_out = sample->out_bytes;
            iface->prev_in = sample->in_bytes;
            iface->prev_out = sample->out_bytes;
            continue;
        }
        if (sample->in_bytes < iface->prev_in) {
            counter_reset = true;
            if (iface->prev_in >= iface->session_base_in) {
                work.finalized_in_bytes = mm_saturating_add_u64(
                    work.finalized_in_bytes,
                    iface->prev_in - iface->session_base_in);
            }
            iface->session_base_in = sample->in_bytes;
        } else {
            rate_delta_in = mm_saturating_add_u64(
                rate_delta_in, sample->in_bytes - iface->prev_in);
        }
        if (sample->out_bytes < iface->prev_out) {
            counter_reset = true;
            if (iface->prev_out >= iface->session_base_out) {
                work.finalized_out_bytes = mm_saturating_add_u64(
                    work.finalized_out_bytes,
                    iface->prev_out - iface->session_base_out);
            }
            iface->session_base_out = sample->out_bytes;
        } else {
            rate_delta_out = mm_saturating_add_u64(
                rate_delta_out, sample->out_bytes - iface->prev_out);
        }
        iface->prev_in = sample->in_bytes;
        iface->prev_out = sample->out_bytes;
    }

    uint64_t session_in = work.finalized_in_bytes;
    uint64_t session_out = work.finalized_out_bytes;
    for (int d = 0; d < work.interface_count; d++) {
        const MMNetworkInterfaceState *iface = &work.interfaces[d];
        if (iface->prev_in >= iface->session_base_in) {
            session_in = mm_saturating_add_u64(
                session_in, iface->prev_in - iface->session_base_in);
        }
        if (iface->prev_out >= iface->session_base_out) {
            session_out = mm_saturating_add_u64(
                session_out, iface->prev_out - iface->session_base_out);
        }
    }

    double elapsed = work.has_rate_baseline
        ? (now_uptime - work.last_sample_uptime) : 0.0;
    bool rate_available = work.has_rate_baseline && !set_changed &&
                          !counter_reset && isfinite(elapsed) &&
                          elapsed >= 0.1 && elapsed <= 15.0;
    int unavailable_reason = MM_NETWORK_REASON_NONE;
    if (!rate_available) {
        if (!had_rate_baseline) {
            unavailable_reason = baseline_reason != MM_NETWORK_REASON_NONE
                ? baseline_reason : MM_NETWORK_REASON_BASELINE;
        } else if (set_changed) {
            unavailable_reason = MM_NETWORK_REASON_INTERFACE_SET_CHANGED;
        } else if (counter_reset) {
            unavailable_reason = MM_NETWORK_REASON_COUNTER_RESET;
        } else if (!isfinite(elapsed) || elapsed > 15.0) {
            unavailable_reason = MM_NETWORK_REASON_INTERVAL_TOO_LONG;
        } else {
            unavailable_reason = MM_NETWORK_REASON_INTERVAL_TOO_SHORT;
        }
    }
    out_result->available = true;
    out_result->rate_available = rate_available;
    out_result->unavailable_reason = unavailable_reason;
    out_result->in_bps = rate_available
        ? (double)rate_delta_in / elapsed : 0.0;
    out_result->out_bps = rate_available
        ? (double)rate_delta_out / elapsed : 0.0;
    // Session totals only advance on commit; a warmup result reports
    // the committed session so far, not bytes counted twice later.
    if (commit) {
        out_result->session_in_bytes = session_in;
        out_result->session_out_bytes = session_out;
        work.has_rate_baseline = true;
        work.last_sample_uptime = now_uptime;
        work.rate_unavailable_reason = unavailable_reason;
        *state = work;
    } else {
        uint64_t committed_in = state->finalized_in_bytes;
        uint64_t committed_out = state->finalized_out_bytes;
        for (int d = 0; d < state->interface_count; d++) {
            const MMNetworkInterfaceState *iface = &state->interfaces[d];
            if (iface->prev_in >= iface->session_base_in) {
                committed_in = mm_saturating_add_u64(
                    committed_in, iface->prev_in - iface->session_base_in);
            }
            if (iface->prev_out >= iface->session_base_out) {
                committed_out = mm_saturating_add_u64(
                    committed_out,
                    iface->prev_out - iface->session_base_out);
            }
        }
        out_result->session_in_bytes = committed_in;
        out_result->session_out_bytes = committed_out;
    }
    return true;
}

void mm_disk_io_state_init(MMDiskIOState *state) {
    if (!state) return;
    memset(state, 0, sizeof(*state));
    state->rate_unavailable_reason = MM_DISK_IO_REASON_BASELINE;
}

void mm_disk_io_state_invalidate_rate(MMDiskIOState *state) {
    if (!state) return;
    state->has_rate_baseline = false;
    state->rate_unavailable_reason = MM_DISK_IO_REASON_BASELINE;
}

static MMDiskDriverState *mm_disk_io_find_driver(MMDiskIOState *state,
                                                 uint64_t registry_id) {
    for (int i = 0; i < state->driver_count; i++) {
        if (state->drivers[i].registry_id == registry_id) {
            return &state->drivers[i];
        }
    }
    return NULL;
}

bool mm_disk_io_state_update(MMDiskIOState *state,
                             const MMDiskDriverSample *samples, int sample_count,
                             double now_uptime, MMDiskIOResult *out_result) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!state || !samples || !out_result || !isfinite(now_uptime) ||
        sample_count < 1 || sample_count > MM_MAX_DISK_DRIVERS) {
        if (out_result) {
            out_result->unavailable_reason =
                MM_DISK_IO_REASON_ENUMERATION_FAILED;
        }
        mm_disk_io_state_invalidate_rate(state);
        return false;
    }
    // Validate identity before mutating anything: zero/duplicate IDs mean
    // the enumeration cannot be trusted as a complete physical set.
    for (int i = 0; i < sample_count; i++) {
        if (samples[i].registry_id == 0) {
            out_result->unavailable_reason =
                MM_DISK_IO_REASON_ENUMERATION_FAILED;
            mm_disk_io_state_invalidate_rate(state);
            return false;
        }
        for (int j = i + 1; j < sample_count; j++) {
            if (samples[i].registry_id == samples[j].registry_id) {
                out_result->unavailable_reason =
                    MM_DISK_IO_REASON_ENUMERATION_FAILED;
                mm_disk_io_state_invalidate_rate(state);
                return false;
            }
        }
    }

    bool had_rate_baseline = state->has_rate_baseline;
    int baseline_reason = state->rate_unavailable_reason;
    bool set_changed = (sample_count != state->driver_count);
    bool counter_reset = false;
    uint64_t rate_delta_read = 0;
    uint64_t rate_delta_write = 0;

    // Finalize removed drivers at their last known counters so unplugging
    // a drive never erases the bytes it already contributed this session.
    int i = 0;
    while (i < state->driver_count) {
        MMDiskDriverState *driver = &state->drivers[i];
        bool still_present = false;
        for (int s = 0; s < sample_count; s++) {
            if (samples[s].registry_id == driver->registry_id) {
                still_present = true;
                break;
            }
        }
        if (still_present) {
            i++;
            continue;
        }
        set_changed = true;
        if (driver->prev_read >= driver->session_base_read) {
            state->finalized_read_bytes = mm_saturating_add_u64(
                state->finalized_read_bytes,
                driver->prev_read - driver->session_base_read);
        }
        if (driver->prev_write >= driver->session_base_write) {
            state->finalized_write_bytes = mm_saturating_add_u64(
                state->finalized_write_bytes,
                driver->prev_write - driver->session_base_write);
        }
        state->driver_count--;
        state->drivers[i] = state->drivers[state->driver_count];
        memset(&state->drivers[state->driver_count], 0,
               sizeof(state->drivers[state->driver_count]));
    }

    for (int s = 0; s < sample_count; s++) {
        const MMDiskDriverSample *sample = &samples[s];
        MMDiskDriverState *driver =
            mm_disk_io_find_driver(state, sample->registry_id);
        if (!driver) {
            // New driver: baseline at first-seen counters. I/O it did
            // before first sight is not this session's, and it contributes
            // no rate delta for the interval in which it appeared.
            set_changed = true;
            driver = &state->drivers[state->driver_count++];
            driver->registry_id = sample->registry_id;
            driver->session_base_read = sample->read_bytes;
            driver->session_base_write = sample->write_bytes;
            driver->prev_read = sample->read_bytes;
            driver->prev_write = sample->write_bytes;
            continue;
        }
        if (sample->read_bytes < driver->prev_read) {
            // Counter reset/wrap: preserve the segment up to the last
            // known value, rebase this direction only, no rate this tick.
            counter_reset = true;
            if (driver->prev_read >= driver->session_base_read) {
                state->finalized_read_bytes = mm_saturating_add_u64(
                    state->finalized_read_bytes,
                    driver->prev_read - driver->session_base_read);
            }
            driver->session_base_read = sample->read_bytes;
        } else {
            rate_delta_read = mm_saturating_add_u64(
                rate_delta_read, sample->read_bytes - driver->prev_read);
        }
        if (sample->write_bytes < driver->prev_write) {
            counter_reset = true;
            if (driver->prev_write >= driver->session_base_write) {
                state->finalized_write_bytes = mm_saturating_add_u64(
                    state->finalized_write_bytes,
                    driver->prev_write - driver->session_base_write);
            }
            driver->session_base_write = sample->write_bytes;
        } else {
            rate_delta_write = mm_saturating_add_u64(
                rate_delta_write, sample->write_bytes - driver->prev_write);
        }
        driver->prev_read = sample->read_bytes;
        driver->prev_write = sample->write_bytes;
    }

    uint64_t session_read = state->finalized_read_bytes;
    uint64_t session_write = state->finalized_write_bytes;
    for (int d = 0; d < state->driver_count; d++) {
        const MMDiskDriverState *driver = &state->drivers[d];
        if (driver->prev_read >= driver->session_base_read) {
            session_read = mm_saturating_add_u64(
                session_read, driver->prev_read - driver->session_base_read);
        }
        if (driver->prev_write >= driver->session_base_write) {
            session_write = mm_saturating_add_u64(
                session_write, driver->prev_write - driver->session_base_write);
        }
    }

    double elapsed = state->has_rate_baseline
        ? (now_uptime - state->last_sample_uptime) : 0.0;
    bool rate_available = state->has_rate_baseline && !set_changed &&
                          !counter_reset && isfinite(elapsed) &&
                          elapsed >= 0.1 && elapsed <= 15.0;

    int unavailable_reason = MM_DISK_IO_REASON_NONE;
    if (!rate_available) {
        if (!had_rate_baseline) {
            unavailable_reason = baseline_reason != MM_DISK_IO_REASON_NONE
                ? baseline_reason : MM_DISK_IO_REASON_BASELINE;
        } else if (set_changed) {
            unavailable_reason = MM_DISK_IO_REASON_DRIVER_SET_CHANGED;
        } else if (counter_reset) {
            unavailable_reason = MM_DISK_IO_REASON_COUNTER_RESET;
        } else if (!isfinite(elapsed) || elapsed > 15.0) {
            unavailable_reason = MM_DISK_IO_REASON_INTERVAL_TOO_LONG;
        } else {
            unavailable_reason = MM_DISK_IO_REASON_INTERVAL_TOO_SHORT;
        }
    }
    out_result->available = true;
    out_result->rate_available = rate_available;
    out_result->unavailable_reason = unavailable_reason;
    out_result->read_bps = rate_available
        ? (double)rate_delta_read / elapsed : 0.0;
    out_result->write_bps = rate_available
        ? (double)rate_delta_write / elapsed : 0.0;
    out_result->session_read_bytes = session_read;
    out_result->session_write_bytes = session_write;

    // Every successful enumeration becomes the next rate baseline, even
    // when this tick's rate was unavailable (first sample, wake, plug /
    // unplug, reset, long gap): the following interval is clean again.
    state->has_rate_baseline = true;
    state->last_sample_uptime = now_uptime;
    state->rate_unavailable_reason = unavailable_reason;
    return true;
}

const char *mm_memory_pressure_label(MMMemoryPressure p) {
    switch (p) {
        case MMMemoryPressureNormal:   return "Normal";
        case MMMemoryPressureWarning:  return "Warning";
        case MMMemoryPressureCritical: return "Critical";
        case MMMemoryPressureUnknown:
        default:                       return "Unknown";
    }
}

MMMemoryPressure mm_memory_pressure_from_raw(int32_t raw) {
    switch (raw) {
        case MMMemoryPressureNormal:   return MMMemoryPressureNormal;
        case MMMemoryPressureWarning:  return MMMemoryPressureWarning;
        case MMMemoryPressureCritical: return MMMemoryPressureCritical;
        default:                       return MMMemoryPressureUnknown;
    }
}

bool mm_smc_response_ok(bool kern_success, uint8_t result_byte) {
    return kern_success && result_byte == 0;
}

bool mm_network_record_is_valid(size_t remaining, size_t msglen,
                                bool is_ifinfo2, size_t ifinfo2_size) {
    // Every routing record starts with msglen/version/type (4 bytes);
    // msglen must at least cover that prefix and stay in the buffer.
    if (remaining < 4 || msglen < 4 || msglen > remaining) return false;
    if (is_ifinfo2 && msglen < ifinfo2_size) return false;
    return true;
}

const char *mm_wifi_quality_label(bool power_on, bool connected, int rssi) {
    if (!power_on)  return "Off";
    if (!connected || rssi >= 0) return "Disconnected";
    if (rssi >= -50) return "Excellent";
    if (rssi >= -65) return "Good";
    if (rssi >= -75) return "Fair";
    return "Weak";
}

// MARK: - Top CPU processes

bool mm_top_process_attempt_due(bool full_mode, bool detail_visible,
                                double now, double last_attempt) {
    return full_mode && detail_visible && isfinite(now) && now >= 0.0 &&
           (!isfinite(last_attempt) || last_attempt < 0.0 ||
            now < last_attempt || now - last_attempt >= MM_TOP_PROCESS_INTERVAL_SECONDS);
}

bool mm_proc_cpu_percent(const MMProcCPUSample *prev,
                         const MMProcCPUSample *curr,
                         uint32_t timebase_numer, uint32_t timebase_denom,
                         double *out_percent) {
    if (!prev || !curr || !out_percent || curr->pid <= 0 ||
        prev->pid != curr->pid || curr->start_sec == 0 ||
        curr->start_sec != prev->start_sec ||
        curr->start_usec >= 1000000 || curr->start_usec != prev->start_usec ||
        curr->total_cpu_ticks < prev->total_cpu_ticks ||
        !isfinite(prev->sample_uptime) || prev->sample_uptime < 0.0 ||
        !isfinite(curr->sample_uptime) || curr->sample_uptime < 0.0 ||
        !timebase_numer || !timebase_denom) {
        return false;
    }
    double elapsed = curr->sample_uptime - prev->sample_uptime;
    if (!isfinite(elapsed) || elapsed < MM_TOP_PROCESS_MIN_DELTA_SECONDS ||
        elapsed > MM_TOP_PROCESS_MAX_DELTA_SECONDS) return false;
    double delta_ticks = (double)(curr->total_cpu_ticks - prev->total_cpu_ticks);
    double pct = delta_ticks * ((double)timebase_numer / timebase_denom) /
                 (elapsed * 1e9) * 100.0;
    if (!isfinite(pct)) return false;
    // A process cannot burn more than every logical core at once
    // (100% = one core, so multithreaded processes legitimately
    // exceed 100%). Reject a corrupt/jumping counter instead of
    // ranking it first; this is a sanity ceiling, not a clamp.
    if (pct > 100.0 * MM_MAX_CPU_CORES) return false;
    *out_percent = pct;
    return true;
}

void mm_top_processes_insert(MMTopProcess *list, int *count, int max_count,
                             int32_t pid, const char *name,
                             double cpu_percent) {
    if (!list || !count || max_count <= 0 || pid <= 0 || !name || name[0] == '\0') {
        return;
    }
    if (!isfinite(cpu_percent) || cpu_percent <= 0.0) return;

    int n = *count;
    if (n < 0) n = 0;
    if (n > max_count) n = max_count;

    int pos = n;
    for (int i = 0; i < n; i++) {
        if (cpu_percent > list[i].cpuPercent ||
            (cpu_percent == list[i].cpuPercent && pid < list[i].pid)) {
            pos = i;
            break;
        }
    }
    if (pos >= max_count) return;

    int new_count = (n < max_count) ? (n + 1) : max_count;
    for (int i = new_count - 1; i > pos; i--) {
        list[i] = list[i - 1];
    }
    list[pos].pid = pid;
    strncpy(list[pos].name, name, sizeof(list[pos].name) - 1);
    list[pos].name[sizeof(list[pos].name) - 1] = '\0';
    list[pos].cpuPercent = cpu_percent;
    *count = new_count;
}

static int mm_hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

bool mm_smc_decode_value(uint32_t data_type, const uint8_t *bytes, uint32_t size,
                         double *out_value) {
    if (!bytes || !out_value || size == 0) return false;
    char type[4] = {
        (char)(data_type >> 24), (char)(data_type >> 16),
        (char)(data_type >> 8), (char)data_type,
    };
    double value = 0.0;
    if (memcmp(type, "flt ", 4) == 0 && size == 4) {
        // IEEE-754 float32, little-endian on Apple Silicon (explicit byte
        // assembly, not a native-endian memcpy).
        uint32_t bits = (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
                        ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
        float f = 0.0f;
        memcpy(&f, &bits, sizeof(f));
        value = (double)f;
    } else if (size == 2 &&
               (memcmp(type, "fp", 2) == 0 || memcmp(type, "sp", 2) == 0)) {
        // fpXY/spXY: 16-bit big-endian fixed point, Y hex digit = fraction
        // bits. Covers fpe2 (BE16/4) and sp78 ((int16)BE16/256).
        int frac = mm_hex_digit(type[3]);
        if (frac < 0 || mm_hex_digit(type[2]) < 0) return false;
        uint16_t raw = (uint16_t)(((uint16_t)bytes[0] << 8) | bytes[1]);
        double divisor = (double)(1u << frac);
        value = (type[0] == 's') ? (double)(int16_t)raw / divisor
                                 : (double)raw / divisor;
    } else if (memcmp(type, "ui8 ", 4) == 0 && size == 1) {
        value = (double)bytes[0];
    } else {
        // Unknown type (including ioft/ui16/ui32, whose interpretation is
        // not needed for any mapped key): do not guess.
        return false;
    }
    if (!isfinite(value)) return false;
    *out_value = value;
    return true;
}
