#include "SystemMonitor.h"

#include <math.h>
#include <stdio.h>

void mm_format_rate(double bps, char *buf, size_t len) {
    if (!buf || len == 0) return;
    if (!isfinite(bps) || bps < 0.0) bps = 0.0;
    // Decimal (1000-based) transfer rates, matching mm_format_bytes
    // and macOS Activity Monitor Disk/Network units. Thresholds sit
    // at each tier's rounding boundary so a value never prints as
    // "1000 B/s", "1000 KB/s", or "1000.0 MB/s".
    if (bps >= 999950000.0) {
        snprintf(buf, len, "%.2f GB/s", bps / 1e9);
    } else if (bps >= 999500.0) {
        snprintf(buf, len, "%.1f MB/s", bps / 1e6);
    } else if (bps >= 999.5) {
        snprintf(buf, len, "%.0f KB/s", bps / 1e3);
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

int mm_nvme_kelvin_to_celsius(int kelvin) {
    return (int)lround((double)kelvin - 273.15);
}

