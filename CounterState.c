#include "SystemMonitor.h"

#include <math.h>
#include <string.h>

// MARK: - Unified per-entity counter state (disk drivers + network interfaces)
//
// The disk I/O and network counter state machines were two copies of
// the same logic: per-entity identity, session segments finalized on
// removal/reset per direction, and a rate only for an unchanged set
// with no reset and a 0.1..15 s interval. They now share one generic
// core over two counter directions; the public disk/network types and
// reason codes are unchanged, and each wrapper converts to/from the
// generic form (at most 32 entities, once per sample). The only
// behavioral difference between the two callers is preserved as a
// parameter: network warmup passes commit=false, computing the rate
// against the existing baseline without advancing it or adding
// session bytes; disk always commits.

_Static_assert(MM_MAX_DISK_DRIVERS == 32, "generic counter capacity");
_Static_assert(MM_MAX_NETWORK_INTERFACES == 32, "generic counter capacity");

#define MM_COUNTER_MAX_ENTITIES 32

typedef struct {
    uint64_t identity;
    uint64_t session_base[2];
    uint64_t prev[2];
} MMCounterEntry;

typedef struct {
    MMCounterEntry entries[MM_COUNTER_MAX_ENTITIES];
    int      count;
    uint64_t finalized[2];
    bool     has_rate_baseline;
    double   last_sample_uptime;
    int      rate_unavailable_reason;
} MMCounterState;

typedef struct {
    uint64_t identity;
    uint64_t counters[2];
} MMCounterSample;

typedef struct {
    int none;
    int baseline;
    int set_changed;
    int counter_reset;
    int interval_too_short;
    int interval_too_long;
    int enumeration_failed;
} MMCounterReasons;

typedef struct {
    bool     available;
    bool     rate_available;
    int      unavailable_reason;
    double   bps[2];
    uint64_t session_bytes[2];
} MMCounterResult;

static uint64_t mm_saturating_add_u64(uint64_t a, uint64_t b) {
    return (UINT64_MAX - a < b) ? UINT64_MAX : a + b;
}

static void mm_counter_invalidate_rate(MMCounterState *state,
                                       const MMCounterReasons *reasons) {
    state->has_rate_baseline = false;
    state->rate_unavailable_reason = reasons->baseline;
}

static MMCounterEntry *mm_counter_find(MMCounterState *state,
                                       uint64_t identity) {
    for (int i = 0; i < state->count; i++) {
        if (state->entries[i].identity == identity) {
            return &state->entries[i];
        }
    }
    return NULL;
}

// Fold one enumeration into the state. With commit=false the rate is
// computed against the existing baseline without advancing it or
// adding session bytes, and the passed state is left untouched
// (including on failure); with commit=true a failed enumeration
// breaks rate continuity without erasing session bytes.
static bool mm_counter_state_update(MMCounterState *state,
                                    const MMCounterSample *samples,
                                    int sample_count, double now_uptime,
                                    bool commit,
                                    const MMCounterReasons *reasons,
                                    MMCounterResult *out_result) {
    memset(out_result, 0, sizeof(*out_result));
    if (!samples || !isfinite(now_uptime) ||
        sample_count < 1 || sample_count > MM_COUNTER_MAX_ENTITIES) {
        out_result->unavailable_reason = reasons->enumeration_failed;
        if (commit) mm_counter_invalidate_rate(state, reasons);
        return false;
    }
    // Validate identity before mutating anything: zero/duplicate IDs
    // mean the enumeration cannot be trusted as a complete set.
    for (int i = 0; i < sample_count; i++) {
        if (samples[i].identity == 0) {
            out_result->unavailable_reason = reasons->enumeration_failed;
            if (commit) mm_counter_invalidate_rate(state, reasons);
            return false;
        }
        for (int j = i + 1; j < sample_count; j++) {
            if (samples[i].identity == samples[j].identity) {
                out_result->unavailable_reason =
                    reasons->enumeration_failed;
                if (commit) mm_counter_invalidate_rate(state, reasons);
                return false;
            }
        }
    }

    // Work on a copy so a non-committing (warmup) update never
    // advances the baseline or session totals.
    MMCounterState work = *state;
    bool had_rate_baseline = work.has_rate_baseline;
    int baseline_reason = work.rate_unavailable_reason;
    bool set_changed = (sample_count != work.count);
    bool counter_reset = false;
    uint64_t rate_delta[2] = {0, 0};

    // Finalize removed entities at their last known counters so
    // removal never erases bytes already contributed this session.
    int i = 0;
    while (i < work.count) {
        MMCounterEntry *entry = &work.entries[i];
        bool still_present = false;
        for (int s = 0; s < sample_count; s++) {
            if (samples[s].identity == entry->identity) {
                still_present = true;
                break;
            }
        }
        if (still_present) {
            i++;
            continue;
        }
        set_changed = true;
        for (int d = 0; d < 2; d++) {
            if (entry->prev[d] >= entry->session_base[d]) {
                work.finalized[d] = mm_saturating_add_u64(
                    work.finalized[d],
                    entry->prev[d] - entry->session_base[d]);
            }
        }
        work.count--;
        work.entries[i] = work.entries[work.count];
        memset(&work.entries[work.count], 0,
               sizeof(work.entries[work.count]));
    }

    for (int s = 0; s < sample_count; s++) {
        const MMCounterSample *sample = &samples[s];
        MMCounterEntry *entry = mm_counter_find(&work, sample->identity);
        if (!entry) {
            // New entity: baseline at first-seen counters. I/O it did
            // before first sight is not this session's, and it
            // contributes no rate delta for the interval in which it
            // appeared.
            set_changed = true;
            entry = &work.entries[work.count++];
            entry->identity = sample->identity;
            for (int d = 0; d < 2; d++) {
                entry->session_base[d] = sample->counters[d];
                entry->prev[d] = sample->counters[d];
            }
            continue;
        }
        for (int d = 0; d < 2; d++) {
            if (sample->counters[d] < entry->prev[d]) {
                // Counter reset/wrap: preserve the segment up to the
                // last known value, rebase this direction only, no
                // rate this tick.
                counter_reset = true;
                if (entry->prev[d] >= entry->session_base[d]) {
                    work.finalized[d] = mm_saturating_add_u64(
                        work.finalized[d],
                        entry->prev[d] - entry->session_base[d]);
                }
                entry->session_base[d] = sample->counters[d];
            } else {
                rate_delta[d] = mm_saturating_add_u64(
                    rate_delta[d], sample->counters[d] - entry->prev[d]);
            }
            entry->prev[d] = sample->counters[d];
        }
    }

    uint64_t session[2] = {work.finalized[0], work.finalized[1]};
    for (int e = 0; e < work.count; e++) {
        const MMCounterEntry *entry = &work.entries[e];
        for (int d = 0; d < 2; d++) {
            if (entry->prev[d] >= entry->session_base[d]) {
                session[d] = mm_saturating_add_u64(
                    session[d], entry->prev[d] - entry->session_base[d]);
            }
        }
    }

    double elapsed = work.has_rate_baseline
        ? (now_uptime - work.last_sample_uptime) : 0.0;
    bool rate_available = work.has_rate_baseline && !set_changed &&
                          !counter_reset && isfinite(elapsed) &&
                          elapsed >= 0.1 && elapsed <= 15.0;
    int unavailable_reason = reasons->none;
    if (!rate_available) {
        if (!had_rate_baseline) {
            unavailable_reason = baseline_reason != reasons->none
                ? baseline_reason : reasons->baseline;
        } else if (set_changed) {
            unavailable_reason = reasons->set_changed;
        } else if (counter_reset) {
            unavailable_reason = reasons->counter_reset;
        } else if (!isfinite(elapsed) || elapsed > 15.0) {
            unavailable_reason = reasons->interval_too_long;
        } else {
            unavailable_reason = reasons->interval_too_short;
        }
    }
    out_result->available = true;
    out_result->rate_available = rate_available;
    out_result->unavailable_reason = unavailable_reason;
    for (int d = 0; d < 2; d++) {
        out_result->bps[d] = rate_available
            ? (double)rate_delta[d] / elapsed : 0.0;
    }
    if (commit) {
        // Every successful enumeration becomes the next rate
        // baseline, even when this tick's rate was unavailable
        // (first sample, wake, plug/unplug, reset, long gap): the
        // following interval is clean again.
        out_result->session_bytes[0] = session[0];
        out_result->session_bytes[1] = session[1];
        work.has_rate_baseline = true;
        work.last_sample_uptime = now_uptime;
        work.rate_unavailable_reason = unavailable_reason;
        *state = work;
    } else {
        // Session totals only advance on commit; a warmup result
        // reports the committed session so far, not bytes counted
        // twice later.
        uint64_t committed[2] = {state->finalized[0], state->finalized[1]};
        for (int e = 0; e < state->count; e++) {
            const MMCounterEntry *entry = &state->entries[e];
            for (int d = 0; d < 2; d++) {
                if (entry->prev[d] >= entry->session_base[d]) {
                    committed[d] = mm_saturating_add_u64(
                        committed[d],
                        entry->prev[d] - entry->session_base[d]);
                }
            }
        }
        out_result->session_bytes[0] = committed[0];
        out_result->session_bytes[1] = committed[1];
    }
    return true;
}

// MARK: - Per-driver disk I/O state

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

bool mm_disk_io_state_update(MMDiskIOState *state,
                             const MMDiskDriverSample *samples, int sample_count,
                             double now_uptime, MMDiskIOResult *out_result) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!state || !out_result) {
        if (out_result) {
            out_result->unavailable_reason =
                MM_DISK_IO_REASON_ENUMERATION_FAILED;
        }
        mm_disk_io_state_invalidate_rate(state);
        return false;
    }
    MMCounterState generic;
    memset(&generic, 0, sizeof(generic));
    generic.count = state->driver_count;
    for (int i = 0; i < state->driver_count; i++) {
        generic.entries[i].identity = state->drivers[i].registry_id;
        generic.entries[i].session_base[0] =
            state->drivers[i].session_base_read;
        generic.entries[i].session_base[1] =
            state->drivers[i].session_base_write;
        generic.entries[i].prev[0] = state->drivers[i].prev_read;
        generic.entries[i].prev[1] = state->drivers[i].prev_write;
    }
    generic.finalized[0] = state->finalized_read_bytes;
    generic.finalized[1] = state->finalized_write_bytes;
    generic.has_rate_baseline = state->has_rate_baseline;
    generic.last_sample_uptime = state->last_sample_uptime;
    generic.rate_unavailable_reason = state->rate_unavailable_reason;

    MMCounterSample generic_samples[MM_COUNTER_MAX_ENTITIES];
    int generic_count = sample_count;
    if (samples && sample_count >= 1 &&
        sample_count <= MM_COUNTER_MAX_ENTITIES) {
        for (int i = 0; i < sample_count; i++) {
            generic_samples[i].identity = samples[i].registry_id;
            generic_samples[i].counters[0] = samples[i].read_bytes;
            generic_samples[i].counters[1] = samples[i].write_bytes;
        }
    }
    static const MMCounterReasons reasons = {
        MM_DISK_IO_REASON_NONE,
        MM_DISK_IO_REASON_BASELINE,
        MM_DISK_IO_REASON_DRIVER_SET_CHANGED,
        MM_DISK_IO_REASON_COUNTER_RESET,
        MM_DISK_IO_REASON_INTERVAL_TOO_SHORT,
        MM_DISK_IO_REASON_INTERVAL_TOO_LONG,
        MM_DISK_IO_REASON_ENUMERATION_FAILED,
    };
    MMCounterResult generic_result;
    bool ok = mm_counter_state_update(
        &generic, samples ? generic_samples : NULL, generic_count,
        now_uptime, true, &reasons, &generic_result);

    state->driver_count = generic.count;
    for (int i = 0; i < generic.count; i++) {
        state->drivers[i].registry_id = generic.entries[i].identity;
        state->drivers[i].session_base_read =
            generic.entries[i].session_base[0];
        state->drivers[i].session_base_write =
            generic.entries[i].session_base[1];
        state->drivers[i].prev_read = generic.entries[i].prev[0];
        state->drivers[i].prev_write = generic.entries[i].prev[1];
    }
    for (int i = generic.count; i < MM_MAX_DISK_DRIVERS; i++) {
        memset(&state->drivers[i], 0, sizeof(state->drivers[i]));
    }
    state->finalized_read_bytes = generic.finalized[0];
    state->finalized_write_bytes = generic.finalized[1];
    state->has_rate_baseline = generic.has_rate_baseline;
    state->last_sample_uptime = generic.last_sample_uptime;
    state->rate_unavailable_reason = generic.rate_unavailable_reason;

    out_result->available = generic_result.available;
    out_result->rate_available = generic_result.rate_available;
    out_result->unavailable_reason = generic_result.unavailable_reason;
    out_result->read_bps = generic_result.bps[0];
    out_result->write_bps = generic_result.bps[1];
    out_result->session_read_bytes = generic_result.session_bytes[0];
    out_result->session_write_bytes = generic_result.session_bytes[1];
    return ok;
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

bool mm_network_state_update(MMNetworkState *state,
                             const MMNetworkInterfaceSample *samples,
                             int sample_count, double now_uptime,
                             bool commit, MMNetworkResult *out_result) {
    if (out_result) memset(out_result, 0, sizeof(*out_result));
    if (!state || !out_result) {
        if (out_result) {
            out_result->unavailable_reason =
                MM_NETWORK_REASON_ENUMERATION_FAILED;
        }
        if (commit) mm_network_state_invalidate_rate(state);
        return false;
    }
    MMCounterState generic;
    memset(&generic, 0, sizeof(generic));
    generic.count = state->interface_count;
    for (int i = 0; i < state->interface_count; i++) {
        generic.entries[i].identity = state->interfaces[i].identity;
        generic.entries[i].session_base[0] =
            state->interfaces[i].session_base_in;
        generic.entries[i].session_base[1] =
            state->interfaces[i].session_base_out;
        generic.entries[i].prev[0] = state->interfaces[i].prev_in;
        generic.entries[i].prev[1] = state->interfaces[i].prev_out;
    }
    generic.finalized[0] = state->finalized_in_bytes;
    generic.finalized[1] = state->finalized_out_bytes;
    generic.has_rate_baseline = state->has_rate_baseline;
    generic.last_sample_uptime = state->last_sample_uptime;
    generic.rate_unavailable_reason = state->rate_unavailable_reason;

    MMCounterSample generic_samples[MM_COUNTER_MAX_ENTITIES];
    if (samples && sample_count >= 1 &&
        sample_count <= MM_COUNTER_MAX_ENTITIES) {
        for (int i = 0; i < sample_count; i++) {
            generic_samples[i].identity = samples[i].identity;
            generic_samples[i].counters[0] = samples[i].in_bytes;
            generic_samples[i].counters[1] = samples[i].out_bytes;
        }
    }
    static const MMCounterReasons reasons = {
        MM_NETWORK_REASON_NONE,
        MM_NETWORK_REASON_BASELINE,
        MM_NETWORK_REASON_INTERFACE_SET_CHANGED,
        MM_NETWORK_REASON_COUNTER_RESET,
        MM_NETWORK_REASON_INTERVAL_TOO_SHORT,
        MM_NETWORK_REASON_INTERVAL_TOO_LONG,
        MM_NETWORK_REASON_ENUMERATION_FAILED,
    };
    MMCounterResult generic_result;
    bool ok = mm_counter_state_update(
        &generic, samples ? generic_samples : NULL, sample_count,
        now_uptime, commit, &reasons, &generic_result);

    state->interface_count = generic.count;
    for (int i = 0; i < generic.count; i++) {
        state->interfaces[i].identity = generic.entries[i].identity;
        state->interfaces[i].session_base_in =
            generic.entries[i].session_base[0];
        state->interfaces[i].session_base_out =
            generic.entries[i].session_base[1];
        state->interfaces[i].prev_in = generic.entries[i].prev[0];
        state->interfaces[i].prev_out = generic.entries[i].prev[1];
    }
    for (int i = generic.count; i < MM_MAX_NETWORK_INTERFACES; i++) {
        memset(&state->interfaces[i], 0, sizeof(state->interfaces[i]));
    }
    state->finalized_in_bytes = generic.finalized[0];
    state->finalized_out_bytes = generic.finalized[1];
    state->has_rate_baseline = generic.has_rate_baseline;
    state->last_sample_uptime = generic.last_sample_uptime;
    state->rate_unavailable_reason = generic.rate_unavailable_reason;

    out_result->available = generic_result.available;
    out_result->rate_available = generic_result.rate_available;
    out_result->unavailable_reason = generic_result.unavailable_reason;
    out_result->in_bps = generic_result.bps[0];
    out_result->out_bps = generic_result.bps[1];
    out_result->session_in_bytes = generic_result.session_bytes[0];
    out_result->session_out_bytes = generic_result.session_bytes[1];
    return ok;
}
