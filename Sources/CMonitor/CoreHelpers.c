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

double mm_sample_midpoint(double begin, double end) {
    if (!isfinite(begin) || !isfinite(end) || begin < 0.0 || end < begin) {
        return NAN;
    }
    return begin + (end - begin) * 0.5;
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

static void mm_copy_bounded(char *out, size_t out_cap, const char *src, size_t src_len) {
    if (!out || out_cap == 0) return;
    size_t n = src_len < out_cap - 1 ? src_len : out_cap - 1;
    if (n > 0) memcpy(out, src, n);
    out[n] = '\0';
}

void mm_process_group_name(const char *exec_path, const char *fallback_name,
                           char *out, size_t out_cap) {
    if (!out || out_cap == 0) return;
    out[0] = '\0';

    if (exec_path && exec_path[0] != '\0') {
        const char *p = exec_path;
        while (*p != '\0') {
            while (*p == '/') p++;
            if (*p == '\0') break;
            const char *start = p;
            while (*p != '\0' && *p != '/') p++;
            size_t len = (size_t)(p - start);
            if (len > 4 && memcmp(start + len - 4, ".app", 4) == 0) {
                mm_copy_bounded(out, out_cap, start, len - 4);
                return;
            }
        }
    }

    if (fallback_name && fallback_name[0] != '\0') {
        mm_copy_bounded(out, out_cap, fallback_name, strlen(fallback_name));
        return;
    }

    if (exec_path && exec_path[0] != '\0') {
        const char *end = exec_path + strlen(exec_path);
        while (end > exec_path && *(end - 1) == '/') end--;
        const char *start = end;
        while (start > exec_path && *(start - 1) != '/') start--;
        if (end > start) {
            mm_copy_bounded(out, out_cap, start, (size_t)(end - start));
        }
    }
}

void mm_top_mem_groups_add(MMTopMemProcess *groups, int *count, int max_groups,
                           int32_t pid, const char *group_name,
                           uint64_t footprint_bytes) {
    if (!groups || !count || max_groups <= 0 || pid <= 0 || !group_name ||
        group_name[0] == '\0' || footprint_bytes == 0) {
        return;
    }

    char bounded[sizeof(groups[0].name)];
    mm_copy_bounded(bounded, sizeof(bounded), group_name, strlen(group_name));

    int n = *count;
    if (n < 0) n = 0;
    if (n > max_groups) n = max_groups;

    for (int i = 0; i < n; i++) {
        if (strcmp(groups[i].name, bounded) == 0) {
            if (groups[i].footprintBytes > UINT64_MAX - footprint_bytes) {
                groups[i].footprintBytes = UINT64_MAX;
            } else {
                groups[i].footprintBytes += footprint_bytes;
            }
            if (groups[i].processCount < INT32_MAX) {
                groups[i].processCount += 1;
            }
            if (pid < groups[i].pid) {
                groups[i].pid = pid;
            }
            *count = n;
            return;
        }
    }

    if (n >= max_groups) {
        *count = n;
        return;
    }
    groups[n].pid = pid;
    memcpy(groups[n].name, bounded, sizeof(groups[n].name));
    groups[n].footprintBytes = footprint_bytes;
    groups[n].processCount = 1;
    *count = n + 1;
}

void mm_top_mem_processes_insert_group(MMTopMemProcess *list, int *count,
                                       int max_count, int32_t pid,
                                       const char *name,
                                       uint64_t footprint_bytes,
                                       int32_t process_count) {
    if (!list || !count || max_count <= 0 || pid <= 0 || !name ||
        name[0] == '\0' || footprint_bytes == 0) {
        return;
    }

    int n = *count;
    if (n < 0) n = 0;
    if (n > max_count) n = max_count;

    int pos = n;
    for (int i = 0; i < n; i++) {
        if (footprint_bytes > list[i].footprintBytes ||
            (footprint_bytes == list[i].footprintBytes && pid < list[i].pid)) {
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
    list[pos].footprintBytes = footprint_bytes;
    list[pos].processCount = process_count < 1 ? 1 : process_count;
    *count = new_count;
}

void mm_top_mem_processes_insert(MMTopMemProcess *list, int *count,
                                 int max_count, int32_t pid, const char *name,
                                 uint64_t footprint_bytes) {
    mm_top_mem_processes_insert_group(list, count, max_count, pid, name,
                                      footprint_bytes, 1);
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
        // IEEE-754 float32, little-endian on Apple silicon (explicit byte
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
