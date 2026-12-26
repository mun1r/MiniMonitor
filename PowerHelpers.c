#include "SystemMonitor.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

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

