#include "SystemMonitor.h"

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

double mm_clamp(double v, double lo, double hi) {
    if (isnan(v)) return lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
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

int mm_natural_cmp(const char *a, const char *b) {
    if (!a || !b) return (a == b) ? 0 : (a ? 1 : -1);
    while (*a && *b) {
        if (isdigit((unsigned char)*a) && isdigit((unsigned char)*b)) {
            char *ea = NULL, *eb = NULL;
            unsigned long long na = strtoull(a, &ea, 10);
            unsigned long long nb = strtoull(b, &eb, 10);
            if (na != nb) return (na < nb) ? -1 : 1;
            a = ea; b = eb;
        } else {
            int ca = tolower((unsigned char)*a);
            int cb = tolower((unsigned char)*b);
            if (ca != cb) return (ca < cb) ? -1 : 1;
            a++; b++;
        }
    }
    if (*a == *b) return 0;
    return *a ? 1 : -1;
}

static bool mm_has_suffix(const char *s, const char *suffix) {
    size_t sl = strlen(s), xl = strlen(suffix);
    return sl >= xl && strcmp(s + sl - xl, suffix) == 0;
}

// Joules per unit for an Energy Model channel. Units differ per channel
// (GPU Energy reports nJ, CPU/ANE/DRAM report mJ), so the channel's own
// unit label decides; mJ is the documented default on M1-M4 when absent.
double mm_energy_unit_scale(const char *unit) {
    if (!unit || unit[0] == '\0') return 1e-3;
    if (strcmp(unit, "J") == 0) return 1.0;
    if (strcmp(unit, "mJ") == 0) return 1e-3;
    if (strcmp(unit, "nJ") == 0) return 1e-9;
    if (strcmp(unit, "uJ") == 0 || strcmp(unit, "\xC2\xB5J") == 0 ||
        strcmp(unit, "\xCE\xBCJ") == 0) {
        return 1e-6;
    }
    // Unknown units (e.g. "kJ") fall through to the mJ default below rather
    // than guessing a scale that could be off by orders of magnitude.
    return 1e-3;
}

// 0 = ignore, 1 = CPU, 2 = GPU Energy, 3 = ANE, 4 = DRAM, 5 = GPU fallback
int mm_ioreport_channel_kind(const char *name) {
    if (!name || name[0] == '\0') return 0;
    if (mm_has_suffix(name, "CPU Energy")) return 1;
    if (strcmp(name, "GPU Energy") == 0) return 2;
    if (strncmp(name, "ANE", 3) == 0) return 3;
    if (strncmp(name, "DRAM", 4) == 0) return 4;
    if (strcmp(name, "GPU") == 0) return 5;
    return 0;
}

void mm_format_rate(double bps, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(bps) || bps < 0.0) bps = 0.0;
    if (bps >= 1048576.0) {
        snprintf(buf, len, "%.1f MB/s", bps / 1048576.0);
    } else if (bps >= 1024.0) {
        snprintf(buf, len, "%.0f KB/s", bps / 1024.0);
    } else {
        snprintf(buf, len, "%.0f B/s", bps);
    }
}

void mm_format_bytes(uint64_t bytes, char *buf, size_t len) {
    if (!buf || len == 0) return;
    double b = (double)bytes;
    if (b >= 1e12) {
        snprintf(buf, len, "%.2f TB", b / 1e12);
    } else if (b >= 1073741824.0) {
        snprintf(buf, len, "%.2f GB", b / 1073741824.0);
    } else if (b >= 1048576.0) {
        snprintf(buf, len, "%.1f MB", b / 1048576.0);
    } else if (b >= 1024.0) {
        snprintf(buf, len, "%.0f KB", b / 1024.0);
    } else {
        snprintf(buf, len, "%llu B", (unsigned long long)bytes);
    }
}

void mm_format_proc_mem(double mb, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(mb) || mb < 0.0) mb = 0.0;
    if (mb >= 1024.0) {
        snprintf(buf, len, "%.1fG", mb / 1024.0);
    } else {
        snprintf(buf, len, "%.0fM", mb);
    }
}

// NVMe spec: 1 data unit = 1000 * 512 bytes = 512,000 bytes.
double mm_nvme_data_units_to_tb(uint64_t lo, uint64_t hi) {
    double units = (double)lo + (double)hi * 18446744073709551616.0;
    return (units * 512000.0) / 1e12;
}

const char *mm_memory_pressure_label(MMMemoryPressure p) {
    switch (p) {
        case MMMemoryPressureWarning:  return "Warning";
        case MMMemoryPressureCritical: return "Critical";
        case MMMemoryPressureNormal:
        default:                       return "Normal";
    }
}

const char *mm_wifi_quality_label(bool power_on, bool connected, int rssi) {
    if (!power_on)  return "Off";
    if (!connected || rssi >= 0) return "Disconnected";
    if (rssi >= -50) return "Excellent";
    if (rssi >= -65) return "Good";
    if (rssi >= -75) return "Fair";
    return "Weak";
}
