#include "SystemMonitorInternal.h"

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool mm_smc_read_cached_value(MMSystemMonitor *m, const MMSMCTempKey *entry,
                                     double *out_value);
static double mm_read_hid_temp(MMSystemMonitor *m, CFTypeRef service);
static int mm_enumerate_smc_temp_keys(MMSystemMonitor *m);

static void mm_temp_reading_clear(MMTempReading *reading, int expected) {
    reading->available = false;
    reading->celsius = 0.0;
    reading->rawCelsius = 0.0;
    reading->validCount = 0;
    reading->expectedCount = expected;
    reading->source = MM_TEMP_SOURCE_NONE;
}

void mm_clear_temp_readings(MMSystemMonitor *m) {
    mm_temp_reading_clear(&m->snap.pCoreHotspot,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_P_HOTSPOT));
    mm_temp_reading_clear(&m->snap.pCoreRepresentative,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_P_REP));
    mm_temp_reading_clear(&m->snap.eCoreHotspot,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_E_HOTSPOT));
    mm_temp_reading_clear(&m->snap.eCoreRepresentative,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_E_REP));
    mm_temp_reading_clear(&m->snap.gpuHotspot,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_GPU_HOTSPOT));
    mm_temp_reading_clear(&m->snap.gpuRepresentative,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_GPU_REP));
    mm_temp_reading_clear(&m->snap.socDie, MM_MAX_PMU_TDIE);
    mm_temp_reading_clear(&m->snap.pmu2Die, MM_MAX_PMU2_TDIE);
    mm_temp_reading_clear(&m->snap.ssdTemp,
                          mm_temp_group_expected_count(MM_TEMP_GROUP_SSD_SMC) + 1);
}

void mm_clear_temp_smoothers(MMSystemMonitor *m) {
    memset(&m->p_hotspot_smooth, 0, sizeof(m->p_hotspot_smooth));
    memset(&m->e_hotspot_smooth, 0, sizeof(m->e_hotspot_smooth));
    memset(&m->gpu_hotspot_smooth, 0, sizeof(m->gpu_hotspot_smooth));
    memset(&m->p_rep_smooth, 0, sizeof(m->p_rep_smooth));
}


// Create the private IOHID temperature client. Enumeration of the
// exact-match services is separate (mm_enumerate_hid_temp) so it can be
// retried/repeated without recreating the client; the client itself is
// recreated only after repeated enumeration failure or a failed first
// post-wake enumeration, in case the service objects were recreated
// across sleep. The dlopen handle is stored once so retries do not
// leak a new handle reference each time.
static bool mm_setup_hid_temp_client(MMSystemMonitor *m) {
    if (m->hid_client) return true;
    if (!m->hid_lib) {
        m->hid_lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit",
                            RTLD_LAZY);
        if (!m->hid_lib) {
            const char *err = dlerror();
            os_log_info(mm_log(),
                        "IOKit dlopen failed for IOHID temperature: %{public}s",
                        err ? err : "unknown");
            return false;
        }
    }

    MMIOHIDCreateFunc create_fn = (MMIOHIDCreateFunc)dlsym(m->hid_lib, "IOHIDEventSystemClientCreate");
    MMIOHIDSetMatchingFunc set_matching_fn = (MMIOHIDSetMatchingFunc)dlsym(m->hid_lib, "IOHIDEventSystemClientSetMatching");
    m->hid_copy_services = (MMIOHIDCopyServicesFunc)dlsym(m->hid_lib, "IOHIDEventSystemClientCopyServices");
    m->hid_copy_property = (MMIOHIDCopyPropertyFunc)dlsym(m->hid_lib, "IOHIDServiceClientCopyProperty");
    m->hid_copy_event = (MMIOHIDCopyEventFunc)dlsym(m->hid_lib, "IOHIDServiceClientCopyEvent");
    m->hid_get_float_value = (MMIOHIDGetFloatValueFunc)dlsym(m->hid_lib, "IOHIDEventGetFloatValue");

    if (!create_fn || !set_matching_fn || !m->hid_copy_services || !m->hid_copy_property ||
        !m->hid_copy_event || !m->hid_get_float_value) {
        os_log_info(mm_log(), "IOHID private symbols unavailable; IOHID temperature disabled");
        m->hid_copy_services = NULL;
        m->hid_copy_property = NULL;
        m->hid_copy_event = NULL;
        m->hid_get_float_value = NULL;
        return false;
    }

    CFTypeRef client = create_fn(kCFAllocatorDefault);
    if (!client) return false;

    int page_val = 0xff00, usage_val = 5;
    CFNumberRef page_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page_val);
    CFNumberRef usage_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage_val);
    CFDictionaryRef matching = NULL;
    if (page_num && usage_num) {
        const void *keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
        const void *vals[2] = { page_num, usage_num };
        matching = CFDictionaryCreate(
            kCFAllocatorDefault, keys, vals, 2,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    if (matching) set_matching_fn(client, matching);
    if (matching) CFRelease(matching);
    if (page_num) CFRelease(page_num);
    if (usage_num) CFRelease(usage_num);
    if (!matching) {
        // A client without the temperature matching dictionary would
        // enumerate the wrong services; discard it and retry setup.
        CFRelease(client);
        return false;
    }
    m->hid_client = client;
    return true;
}

void mm_teardown_hid_temp_client(MMSystemMonitor *m) {
    for (int i = 0; i < m->pmu_tdie_count; i++) {
        if (m->pmu_tdie_services[i]) CFRelease(m->pmu_tdie_services[i]);
        m->pmu_tdie_services[i] = NULL;
    }
    for (int i = 0; i < m->pmu2_tdie_count; i++) {
        if (m->pmu2_tdie_services[i]) CFRelease(m->pmu2_tdie_services[i]);
        m->pmu2_tdie_services[i] = NULL;
    }
    m->pmu_tdie_count = 0;
    m->pmu2_tdie_count = 0;
    if (m->nand_service) CFRelease(m->nand_service);
    m->nand_service = NULL;
    if (m->hid_client) CFRelease(m->hid_client);
    m->hid_client = NULL;
    // hid_lib and the resolved function pointers are kept for the
    // recreation attempt; destroy releases the handle last.
}

static int mm_smc_group_cached_count(MMSystemMonitor *m, int group) {
    int count = 0;
    for (int i = 0; i < m->smc_temp_key_count; i++) {
        if (m->smc_temp_keys[i].group == group) count++;
    }
    return count;
}

// Required-for-display completeness, deliberately weaker than the full
// mapped set: PMU2/NAND/representative tiers are optional fallbacks or
// sublabels, so one permanently missing optional sensor must not make
// enumeration retry forever while every card reads healthy. A card is
// covered when its primary tier or a labeled fallback tier has enough
// cached keys to meet its minimum-valid bound.
bool mm_sensor_setup_complete(MMSystemMonitor *m) {
    bool p_covered =
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_P_HOTSPOT) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_P_HOTSPOT) ||
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_P_TCMZ) >= 1 ||
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_P_MIDDLE) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_P_MIDDLE);
    bool e_covered =
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_E_HOTSPOT) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_E_HOTSPOT) ||
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_E_MIDDLE) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_E_MIDDLE) ||
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_E_REP) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_E_REP);
    bool gpu_covered =
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_GPU_HOTSPOT) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_GPU_HOTSPOT) ||
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_GPU_REP) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_GPU_REP);
    bool soc_covered = m->pmu_tdie_count >= 7 ||
        mm_smc_group_cached_count(m, MM_TEMP_GROUP_SOC_SMC) >=
            mm_temp_group_min_valid(MM_TEMP_GROUP_SOC_SMC);
    return m->smc_conn != 0 && p_covered && e_covered && gpu_covered &&
           soc_covered;
}

// Display readings from the last temperature update. Cached-key counts
// alone do not prove readability (stale services after wake), so
// recovery also keys off whether the cards actually answered.
static bool mm_sensor_readings_complete(MMSystemMonitor *m) {
    return m->snap.pCoreHotspot.available &&
           m->snap.eCoreHotspot.available &&
           m->snap.gpuHotspot.available && m->snap.socDie.available;
}

static int mm_count_readable_hid(MMSystemMonitor *m, CFTypeRef *services,
                                 int count) {
    int readable = 0;
    for (int i = 0; i < count; i++) {
        double value = mm_read_hid_temp(m, services[i]);
        if (isfinite(value) && value >= 10.0 && value <= 125.0) readable++;
    }
    return readable;
}

// One enumeration attempt. Returns true when the service list was
// obtained, even if the mapped families are incomplete; completeness
// is judged by readability below. A partial enumeration never replaces a
// more complete cached family, so a transient short list cannot
// degrade a working reading.
static bool mm_enumerate_hid_temp_once(MMSystemMonitor *m) {
    if (!mm_setup_hid_temp_client(m) || !m->hid_copy_services ||
        !m->hid_copy_property) {
        return false;
    }

    CFArrayRef services = m->hid_copy_services(m->hid_client);
    if (!services) return false;
    CFIndex total = CFArrayGetCount(services);
    if (total <= 0) {
        CFRelease(services);
        return false;
    }

    CFTypeRef new_pmu[MM_MAX_PMU_TDIE] = {0};
    CFTypeRef new_pmu2[MM_MAX_PMU2_TDIE] = {0};
    CFTypeRef new_nand = NULL;
    int new_pmu_count = 0, new_pmu2_count = 0;
    char seen[MM_MAX_PMU_TDIE + MM_MAX_PMU2_TDIE + 1][32];
    int seen_count = 0;

    for (CFIndex i = 0; i < total; i++) {
        CFTypeRef svc = CFArrayGetValueAtIndex(services, i);
        if (!svc) continue;
        char product[128] = {0};
        CFTypeRef prop = m->hid_copy_property(svc, CFSTR("Product"));
        if (prop) {
            if (CFGetTypeID(prop) == CFStringGetTypeID()) {
                CFStringGetCString((CFStringRef)prop, product,
                                   (CFIndex)sizeof(product), kCFStringEncodingUTF8);
            }
            CFRelease(prop);
        }
        int kind = mm_iohid_temp_kind(product);
        if (kind == MM_IOHID_TEMP_NONE) continue;
        bool duplicate = false;
        for (int j = 0; j < seen_count; j++) {
            if (strcmp(seen[j], product) == 0) duplicate = true;
        }
        if (duplicate) continue;
        if (seen_count < (int)(sizeof(seen) / sizeof(seen[0]))) {
            strncpy(seen[seen_count], product, sizeof(seen[0]) - 1);
            seen[seen_count][sizeof(seen[0]) - 1] = '\0';
            seen_count++;
        }
        if (kind == MM_IOHID_TEMP_PMU && new_pmu_count < MM_MAX_PMU_TDIE) {
            new_pmu[new_pmu_count++] = CFRetain(svc);
        } else if (kind == MM_IOHID_TEMP_PMU2 && new_pmu2_count < MM_MAX_PMU2_TDIE) {
            new_pmu2[new_pmu2_count++] = CFRetain(svc);
        } else if (kind == MM_IOHID_TEMP_NAND && !new_nand) {
            new_nand = CFRetain(svc);
        }
    }
    CFRelease(services);

    // Replace a family only when the candidate is provably at least as
    // readable: equal-count stale services after wake must not win over
    // readable ones, and readable cached services must not be traded
    // for an equal-count unreadable enumeration.
    int old_pmu_readable = mm_count_readable_hid(
        m, m->pmu_tdie_services, m->pmu_tdie_count);
    int new_pmu_readable = mm_count_readable_hid(m, new_pmu, new_pmu_count);
    if (new_pmu_readable > old_pmu_readable ||
        (new_pmu_count > m->pmu_tdie_count &&
         new_pmu_readable >= old_pmu_readable) ||
        (m->pmu_tdie_count == 0 && new_pmu_count > 0)) {
        for (int i = 0; i < m->pmu_tdie_count; i++) CFRelease(m->pmu_tdie_services[i]);
        memcpy(m->pmu_tdie_services, new_pmu, sizeof(new_pmu));
        m->pmu_tdie_count = new_pmu_count;
    } else {
        for (int i = 0; i < new_pmu_count; i++) CFRelease(new_pmu[i]);
    }
    int old_pmu2_readable = mm_count_readable_hid(
        m, m->pmu2_tdie_services, m->pmu2_tdie_count);
    int new_pmu2_readable =
        mm_count_readable_hid(m, new_pmu2, new_pmu2_count);
    if (new_pmu2_readable > old_pmu2_readable ||
        (new_pmu2_count > m->pmu2_tdie_count &&
         new_pmu2_readable >= old_pmu2_readable) ||
        (m->pmu2_tdie_count == 0 && new_pmu2_count > 0)) {
        for (int i = 0; i < m->pmu2_tdie_count; i++) CFRelease(m->pmu2_tdie_services[i]);
        memcpy(m->pmu2_tdie_services, new_pmu2, sizeof(new_pmu2));
        m->pmu2_tdie_count = new_pmu2_count;
    } else {
        for (int i = 0; i < new_pmu2_count; i++) CFRelease(new_pmu2[i]);
    }
    if (new_nand) {
        bool old_readable = m->nand_service &&
            mm_count_readable_hid(m, &m->nand_service, 1) > 0;
        bool new_readable = mm_count_readable_hid(m, &new_nand, 1) > 0;
        if (!m->nand_service || (new_readable && !old_readable)) {
            if (m->nand_service) CFRelease(m->nand_service);
            m->nand_service = new_nand;
        } else {
            CFRelease(new_nand);
        }
    }
    os_log_info(mm_log(),
                "IOHID temperature services: PMU tdie %d/%d, PMU2 tdie %d/%d, NAND %{public}s",
                m->pmu_tdie_count, MM_MAX_PMU_TDIE, m->pmu2_tdie_count,
                MM_MAX_PMU2_TDIE, m->nand_service ? "yes" : "no");
    return true;
}

// Enumerate IOHID temperature services and retain the exact-match mapped
// ones: "PMU tdie1..14", "PMU2 tdie1..10", "NAND CH0 temp". No substring
// fallback: tcal/tdev/board sensors are never relabeled as CPU/SoC.
// Returns true when the required PMU family is present (PMU2/NAND are
// optional). Repeated
// failure (or a failed first post-wake attempt) recreates the client
// once, in case its service objects were recreated across sleep.
bool mm_enumerate_hid_temp(MMSystemMonitor *m) {
    bool enumerated = mm_enumerate_hid_temp_once(m);
    if (enumerated && m->pmu_tdie_count >= 7) {
        m->hid_enumerate_failures = 0;
        m->hid_wake_recovery_pending = false;
        return true;
    }

    m->hid_enumerate_failures++;
    bool recreate = m->hid_enumerate_failures >= 3 ||
                    (m->hid_wake_recovery_pending &&
                     (!enumerated || m->pmu_tdie_count < 7));
    m->hid_wake_recovery_pending = false;
    if (!recreate) return false;

    os_log_info(mm_log(), "Recreating IOHID temperature client after failed enumeration");
    mm_teardown_hid_temp_client(m);
    m->hid_enumerate_failures = 0;
    enumerated = mm_enumerate_hid_temp_once(m);
    if (enumerated && m->pmu_tdie_count >= 7) return true;
    m->hid_enumerate_failures = 1;
    return false;
}


// MARK: - Temperature

// Collect one mapped SMC group. Failed reads become NAN so the aggregate
// filter drops them while validCount still reflects how many answered.
static int mm_collect_smc_group(MMSystemMonitor *m, int group,
                                double *values, int cap) {
    int n = 0;
    for (int i = 0; i < m->smc_temp_key_count && n < cap; i++) {
        if (m->smc_temp_keys[i].group != group) continue;
        double value = NAN;
        mm_smc_read_cached_value(m, &m->smc_temp_keys[i], &value);
        values[n++] = value;
    }
    return n;
}

static double mm_read_hid_temp(MMSystemMonitor *m, CFTypeRef service) {
    if (!service || !m->hid_copy_event || !m->hid_get_float_value) return NAN;
    const int64_t kHIDEventTypeTemperature = 15;
    const uint32_t kHIDTemperatureField = (15u << 16);
    CFTypeRef event = m->hid_copy_event(service, kHIDEventTypeTemperature, 0, 0);
    if (!event) return NAN;
    double temp = m->hid_get_float_value(event, kHIDTemperatureField);
    CFRelease(event);
    return temp;
}

static int mm_collect_hid_group(MMSystemMonitor *m, CFTypeRef *services, int count,
                                double *values, int cap) {
    int n = 0;
    for (int i = 0; i < count && n < cap; i++) {
        values[n++] = mm_read_hid_temp(m, services[i]);
    }
    return n;
}

static bool mm_make_temp_reading(const double *values, int count, int mode,
                                 int min_valid, int expected, int source,
                                 MMTempReading *reading) {
    double celsius = 0.0;
    int valid = 0;
    bool ok = mm_temp_aggregate(values, count, mode, min_valid, &celsius, &valid);
    mm_temp_reading_clear(reading, expected);
    reading->validCount = valid;
    if (!ok) return false;
    reading->available = true;
    reading->celsius = celsius;
    reading->rawCelsius = celsius;
    reading->source = source;
    return true;
}

static bool mm_make_smc_group_reading(MMSystemMonitor *m, int group, int mode,
                                      int source, MMTempReading *reading) {
    double values[MM_MAX_SMC_TEMP_KEYS];
    int n = mm_collect_smc_group(m, group, values, MM_MAX_SMC_TEMP_KEYS);
    return mm_make_temp_reading(values, n, mode, mm_temp_group_min_valid(group),
                                mm_temp_group_expected_count(group), source, reading);
}

// Trailing-mean smoothing for hotspot cards. The raw P hotspot max jumps
// with p95 19.8 C between 1 s ticks under CPU load; a 10 s trailing mean
// brings that to p95 2.5 C. Windows are time-based because the sampler
// cadence is 4-6 s, not 1 Hz. A forced re-sample within 1 s replaces the
// last point instead of double-weighting it.
static void mm_apply_temp_smoother(MMTempSmoother *smoother, MMTempReading *reading,
                                   double now, double window_seconds) {
    if (!reading->available) {
        memset(smoother, 0, sizeof(*smoother));
        return;
    }
    if (smoother->source != reading->source) {
        memset(smoother, 0, sizeof(*smoother));
        smoother->source = reading->source;
    }
    if (smoother->count > 0 && now - smoother->times[smoother->count - 1] < 1.0) {
        smoother->times[smoother->count - 1] = now;
        smoother->values[smoother->count - 1] = reading->rawCelsius;
    } else {
        if (smoother->count == MM_TEMP_SMOOTH_SAMPLES) {
            memmove(smoother->times, smoother->times + 1,
                    (MM_TEMP_SMOOTH_SAMPLES - 1) * sizeof(double));
            memmove(smoother->values, smoother->values + 1,
                    (MM_TEMP_SMOOTH_SAMPLES - 1) * sizeof(double));
            smoother->count--;
        }
        smoother->times[smoother->count] = now;
        smoother->values[smoother->count] = reading->rawCelsius;
        smoother->count++;
    }
    double mean = 0.0;
    if (mm_temp_trailing_mean(smoother->times, smoother->values, smoother->count,
                              now, window_seconds, &mean)) {
        reading->celsius = mean;
    }
}

void mm_update_temperature(MMSystemMonitor *m) {
    double now = mm_uptime_seconds();

    // Re-enumerate with bounded backoff while a required-for-display
    // card is uncovered or unreadable, and periodically while healthy
    // (15 min), so a sensor list captured once at launch never locks
    // in a transient failure. A permanently missing optional fallback
    // (PMU2/NAND/representative) does not retry aggressively. Wake
    // forces the next attempt due immediately. Success is recorded
    // after the readings below, because cached counts alone do not
    // prove the services still answer.
    // Creation has already discovered SMC/HID keys, but the very
    // first reading has not happened yet. Do not mistake its empty
    // snapshot for a sensor failure and immediately repeat a full SMC
    // key enumeration. Wake still forces rediscovery via periodic_due.
    bool incomplete = !mm_sensor_setup_complete(m) ||
        (m->last_temp_uptime >= 0.0 && !mm_sensor_readings_complete(m));
    bool periodic_due = now - m->last_sensor_setup_uptime >= 900.0;
    bool setup_attempted = false;
    if (periodic_due ||
        (incomplete && mm_setup_retry_due(&m->sensor_setup_retry, now))) {
        setup_attempted = true;
        m->last_sensor_setup_uptime = now;
        mm_enumerate_hid_temp(m);
        mm_setup_smc(m);
    }

    // Start from unavailable: a failed source shows "--", never a stale
    // value or 0. SMC and IOHID groups are independent of each other.
    mm_clear_temp_readings(m);

    // Representative (low-tier median) readings first: E/GPU hotspot
    // fallbacks reuse them when their hotspot tier is unavailable.
    mm_make_smc_group_reading(m, MM_TEMP_GROUP_P_REP, MM_TEMP_AGG_MEDIAN,
                              MM_TEMP_SOURCE_PRIMARY, &m->snap.pCoreRepresentative);
    mm_make_smc_group_reading(m, MM_TEMP_GROUP_E_REP, MM_TEMP_AGG_MEDIAN,
                              MM_TEMP_SOURCE_PRIMARY, &m->snap.eCoreRepresentative);
    mm_make_smc_group_reading(m, MM_TEMP_GROUP_GPU_REP, MM_TEMP_AGG_MEDIAN,
                              MM_TEMP_SOURCE_PRIMARY, &m->snap.gpuRepresentative);

    // CPU P hotspot: max of hotspot tier -> TCMz -> median of middle tier.
    if (!mm_make_smc_group_reading(m, MM_TEMP_GROUP_P_HOTSPOT, MM_TEMP_AGG_MAX,
                                   MM_TEMP_SOURCE_PRIMARY, &m->snap.pCoreHotspot) &&
        !mm_make_smc_group_reading(m, MM_TEMP_GROUP_P_TCMZ, MM_TEMP_AGG_MAX,
                                   MM_TEMP_SOURCE_FALLBACK, &m->snap.pCoreHotspot)) {
        mm_make_smc_group_reading(m, MM_TEMP_GROUP_P_MIDDLE, MM_TEMP_AGG_MEDIAN,
                                  MM_TEMP_SOURCE_LAST, &m->snap.pCoreHotspot);
    }

    // CPU E hotspot: max of hotspot tier -> median of middle tier ->
    // representative median.
    if (!mm_make_smc_group_reading(m, MM_TEMP_GROUP_E_HOTSPOT, MM_TEMP_AGG_MAX,
                                   MM_TEMP_SOURCE_PRIMARY, &m->snap.eCoreHotspot) &&
        !mm_make_smc_group_reading(m, MM_TEMP_GROUP_E_MIDDLE, MM_TEMP_AGG_MEDIAN,
                                   MM_TEMP_SOURCE_FALLBACK, &m->snap.eCoreHotspot) &&
        m->snap.eCoreRepresentative.available) {
        m->snap.eCoreHotspot = m->snap.eCoreRepresentative;
        m->snap.eCoreHotspot.source = MM_TEMP_SOURCE_LAST;
    }

    // GPU hotspot: max of high tier (sentinels filtered) -> representative.
    if (!mm_make_smc_group_reading(m, MM_TEMP_GROUP_GPU_HOTSPOT, MM_TEMP_AGG_MAX,
                                   MM_TEMP_SOURCE_PRIMARY, &m->snap.gpuHotspot) &&
        m->snap.gpuRepresentative.available) {
        m->snap.gpuHotspot = m->snap.gpuRepresentative;
        m->snap.gpuHotspot.source = MM_TEMP_SOURCE_FALLBACK;
    }

    // SoC/PMU die: median of IOHID PMU tdie -> median of SMC TPD*. PMU2 is
    // a separate family with its own reading and TRD* fallback; the two
    // are never mixed (their CPU-load responses differ ~3x).
    {
        double values[MM_MAX_PMU_TDIE];
        int n = mm_collect_hid_group(m, m->pmu_tdie_services, m->pmu_tdie_count,
                                     values, MM_MAX_PMU_TDIE);
        if (!mm_make_temp_reading(values, n, MM_TEMP_AGG_MEDIAN, 7,
                                  MM_MAX_PMU_TDIE, MM_TEMP_SOURCE_PRIMARY,
                                  &m->snap.socDie)) {
            mm_make_smc_group_reading(m, MM_TEMP_GROUP_SOC_SMC, MM_TEMP_AGG_MEDIAN,
                                      MM_TEMP_SOURCE_FALLBACK, &m->snap.socDie);
        }
    }
    {
        double values[MM_MAX_PMU2_TDIE];
        int n = mm_collect_hid_group(m, m->pmu2_tdie_services, m->pmu2_tdie_count,
                                     values, MM_MAX_PMU2_TDIE);
        if (!mm_make_temp_reading(values, n, MM_TEMP_AGG_MEDIAN, 5,
                                  MM_MAX_PMU2_TDIE, MM_TEMP_SOURCE_PRIMARY,
                                  &m->snap.pmu2Die)) {
            mm_make_smc_group_reading(m, MM_TEMP_GROUP_PMU2_SMC, MM_TEMP_AGG_MEDIAN,
                                      MM_TEMP_SOURCE_FALLBACK, &m->snap.pmu2Die);
        }
    }

    // SSD: median of NAND + TH* (not max; NAND spikes). Fall back to the
    // single TH0p, then NAND alone.
    {
        double values[8];
        int n = 0;
        double th0p = NAN;
        for (int i = 0; i < m->smc_temp_key_count && n < 7; i++) {
            if (m->smc_temp_keys[i].group != MM_TEMP_GROUP_SSD_SMC) continue;
            double value = NAN;
            mm_smc_read_cached_value(m, &m->smc_temp_keys[i], &value);
            if (strcmp(m->smc_temp_keys[i].key, "TH0p") == 0) th0p = value;
            values[n++] = value;
        }
        double nand = mm_read_hid_temp(m, m->nand_service);
        values[n++] = nand;
        if (!mm_make_temp_reading(values, n, MM_TEMP_AGG_MEDIAN, 3, 5,
                                  MM_TEMP_SOURCE_PRIMARY, &m->snap.ssdTemp) &&
            !mm_make_temp_reading(&th0p, 1, MM_TEMP_AGG_MAX, 1, 1,
                                  MM_TEMP_SOURCE_FALLBACK, &m->snap.ssdTemp)) {
            mm_make_temp_reading(&nand, 1, MM_TEMP_AGG_MAX, 1, 1,
                                 MM_TEMP_SOURCE_LAST, &m->snap.ssdTemp);
        }
    }

    mm_apply_temp_smoother(&m->p_hotspot_smooth, &m->snap.pCoreHotspot, now, 10.0);
    mm_apply_temp_smoother(&m->e_hotspot_smooth, &m->snap.eCoreHotspot, now, 5.0);
    mm_apply_temp_smoother(&m->gpu_hotspot_smooth, &m->snap.gpuHotspot, now, 5.0);
    mm_apply_temp_smoother(&m->p_rep_smooth, &m->snap.pCoreRepresentative, now, 5.0);

    if (setup_attempted) {
        if (mm_sensor_setup_complete(m) &&
            mm_sensor_readings_complete(m)) {
            mm_setup_retry_record_success(&m->sensor_setup_retry);
        } else {
            mm_setup_retry_record_failure(&m->sensor_setup_retry, now);
        }
    }
    bool any = m->snap.pCoreHotspot.available || m->snap.eCoreHotspot.available ||
               m->snap.gpuHotspot.available || m->snap.socDie.available ||
               m->snap.ssdTemp.available;
    mm_log_availability(&m->logged_temp_ok, any, "Temperature sensors");
}


// MARK: - AppleSMC (temperature keys, fan, system/adapter power)
//
// Read-only commands only: 9 = GetKeyInfo, 5 = ReadKey, 8 = key-by-index.
// The connection is opened and kept independently of fan readability: a
// missing/failed fan must not take temperature and PSTR/PDTR down with it.

static uint32_t mm_smc_fourcc(const char s[4]) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |
           ((uint32_t)(uint8_t)s[3]);
}

static bool mm_smc_call(io_connect_t conn, MMSMCKeyData *in, MMSMCKeyData *out) {
    if (conn == 0 || !in || !out) return false;
    size_t out_sz = sizeof(*out);
    memset(out, 0, sizeof(*out));
    kern_return_t kr = IOConnectCallStructMethod(
        conn, 2, in, sizeof(*in), out, &out_sz);
    // Do not require out_sz == sizeof(*out) or an echoed key: the
    // AppleSMC user client does not guarantee either, and requiring
    // them rejected every temperature/fan/power read on the target
    // Mac (PR #25 regression). KERN_SUCCESS + result byte is the
    // contract the pre-PR code and the sensor probe both proved.
    (void)out_sz;
    return mm_smc_response_ok(kr == KERN_SUCCESS, out->result);
}

static bool mm_smc_get_key_info(io_connect_t conn, const char key_str[4],
                                uint32_t *out_type, uint32_t *out_size) {
    MMSMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = mm_smc_fourcc(key_str);
    in.data8 = 9; // kSMCGetKeyInfo
    if (!mm_smc_call(conn, &in, &out)) return false;
    if (out.keyInfo.dataSize == 0 || out.keyInfo.dataSize > 32) return false;
    if (out_type) *out_type = out.keyInfo.dataType;
    if (out_size) *out_size = out.keyInfo.dataSize;
    return true;
}

bool mm_smc_read_key(io_connect_t conn, const char key_str[4], MMSMCKeyData *out_data) {
    if (!out_data) return false;
    uint32_t data_type = 0, data_size = 0;
    if (!mm_smc_get_key_info(conn, key_str, &data_type, &data_size)) return false;
    MMSMCKeyData in;
    memset(&in, 0, sizeof(in));
    in.key = mm_smc_fourcc(key_str);
    in.keyInfo.dataSize = data_size;
    in.data8 = 5; // kSMCReadKey
    if (!mm_smc_call(conn, &in, out_data)) return false;
    out_data->keyInfo.dataType = data_type;
    out_data->keyInfo.dataSize = data_size;
    return true;
}

bool mm_smc_read_float(io_connect_t conn, const char key_str[4], double *out_val) {
    MMSMCKeyData data;
    if (!mm_smc_read_key(conn, key_str, &data)) return false;
    return mm_smc_decode_value(data.keyInfo.dataType, data.bytes,
                               data.keyInfo.dataSize, out_val);
}

// Read one enumerated temperature key using its cached key-info (one IPC
// instead of GetKeyInfo + ReadKey on every sample).
static bool mm_smc_read_entry_value(io_connect_t conn,
                                    const MMSMCTempKey *entry,
                                    double *out_value) {
    if (conn == 0 || !entry || !out_value) return false;
    MMSMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = mm_smc_fourcc(entry->key);
    in.keyInfo.dataSize = entry->data_size;
    in.data8 = 5; // kSMCReadKey
    if (!mm_smc_call(conn, &in, &out)) return false;
    return mm_smc_decode_value(entry->data_type, out.bytes, entry->data_size,
                               out_value);
}

static bool mm_smc_read_cached_value(MMSystemMonitor *m, const MMSMCTempKey *entry,
                                     double *out_value) {
    return mm_smc_read_entry_value(m->smc_conn, entry, out_value);
}

// Score a candidate/cached SMC key set by required-group coverage,
// then readable keys, then count. Replacement requires a strictly
// better score, so equal-count unreadable enumerations never displace
// readable cached keys (and readable candidates displace stale ones).
static int mm_smc_temp_key_score(MMSystemMonitor *m,
                                 const MMSMCTempKey *keys, int count) {
    int group_counts[MM_TEMP_GROUP_COUNT] = {0};
    int readable = 0;
    for (int i = 0; i < count; i++) {
        if (keys[i].group > 0 && keys[i].group < MM_TEMP_GROUP_COUNT) {
            group_counts[keys[i].group]++;
        }
        double value = 0.0;
        if (mm_smc_read_entry_value(m->smc_conn, &keys[i], &value)) {
            readable++;
        }
    }
    int covered = 0;
    const int required[] = {
        MM_TEMP_GROUP_P_HOTSPOT, MM_TEMP_GROUP_E_HOTSPOT,
        MM_TEMP_GROUP_GPU_HOTSPOT, MM_TEMP_GROUP_SOC_SMC,
    };
    for (size_t i = 0; i < sizeof(required) / sizeof(required[0]); i++) {
        if (group_counts[required[i]] >=
            mm_temp_group_min_valid(required[i])) {
            covered++;
        }
    }
    return covered * 100000 + readable * 1000 + count;
}

static bool mm_smc_key_at_index(io_connect_t conn, uint32_t index, char key_out[5]) {
    MMSMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.data8 = 8; // kSMCGetKeyFromIndex
    in.data32 = index;
    if (!mm_smc_call(conn, &in, &out)) return false;
    key_out[0] = (char)(out.key >> 24);
    key_out[1] = (char)(out.key >> 16);
    key_out[2] = (char)(out.key >> 8);
    key_out[3] = (char)out.key;
    key_out[4] = '\0';
    return true;
}

// Enumerate every SMC key (#KEY + key-by-index; 1369 keys on the target
// machine) and cache key-info for the mapped temperature keys only.
// Returns the mapped-key count now cached, or -1 when the fundamental
// #KEY probe fails (a sign the connection itself may be stale). A
// partial/unreadable enumeration never replaces a better cached set.
static int mm_enumerate_smc_temp_keys(MMSystemMonitor *m) {
    if (m->smc_conn == 0) return -1;
    MMSMCKeyData nkey;
    if (!mm_smc_read_key(m->smc_conn, "#KEY", &nkey) ||
        nkey.keyInfo.dataSize < 4) {
        return -1;
    }
    // "#KEY" payload is a big-endian uint32 count.
    uint32_t total = ((uint32_t)nkey.bytes[0] << 24) |
                     ((uint32_t)nkey.bytes[1] << 16) |
                     ((uint32_t)nkey.bytes[2] << 8) |
                     (uint32_t)nkey.bytes[3];
    if (total == 0 || total > 8192) return -1;

    MMSMCTempKey found[MM_MAX_SMC_TEMP_KEYS];
    int found_count = 0;
    for (uint32_t i = 0; i < total; i++) {
        char key[5] = {0};
        if (!mm_smc_key_at_index(m->smc_conn, i, key)) continue;
        int group = mm_temp_group_for_smc_key(key);
        if (group == MM_TEMP_GROUP_NONE) continue;
        bool duplicate = false;
        for (int j = 0; j < found_count; j++) {
            if (strcmp(found[j].key, key) == 0) duplicate = true;
        }
        if (duplicate || found_count >= MM_MAX_SMC_TEMP_KEYS) continue;
        uint32_t data_type = 0, data_size = 0;
        if (!mm_smc_get_key_info(m->smc_conn, key, &data_type, &data_size)) {
            continue;
        }
        MMSMCTempKey *entry = &found[found_count++];
        memcpy(entry->key, key, sizeof(entry->key));
        entry->data_type = data_type;
        entry->data_size = data_size;
        entry->group = group;
    }
    if (found_count > 0 &&
        (m->smc_temp_key_count == 0 ||
         mm_smc_temp_key_score(m, found, found_count) >
             mm_smc_temp_key_score(m, m->smc_temp_keys,
                                   m->smc_temp_key_count))) {
        memcpy(m->smc_temp_keys, found, sizeof(found));
        m->smc_temp_key_count = found_count;
    }
    os_log_info(mm_log(), "SMC temperature keys: %d mapped of %u enumerated",
                m->smc_temp_key_count, total);
    return m->smc_temp_key_count;
}

// Fan discovery only. Failure leaves smc_fan_count = 0 and the SMC
// connection open for temperature/power; discovery is retried with
// bounded backoff from mm_update_fan.
static bool mm_setup_smc_fan(MMSystemMonitor *m) {
    double now = mm_uptime_seconds();
    m->last_fan_setup_uptime = now;
    m->smc_fan_count = 0;
    bool found = false;
    if (m->smc_conn != 0) {
        double fnum = 0.0;
        if (mm_smc_read_float(m->smc_conn, "FNum", &fnum) &&
            isfinite(fnum) && fnum >= 1.0 && fnum <= 10.0 &&
            fnum == floor(fnum)) {
            int count = (int)fnum;
            m->smc_fan_count = count;
            for (int i = 0; i < count; i++) {
                char key[5] = { 'F', (char)('0' + i), 'M', 'x', '\0' };
                double max_rpm = 0.0;
                m->smc_fan_max_rpm[i] = 0.0;
                if (mm_smc_read_float(m->smc_conn, key, &max_rpm) &&
                    max_rpm > 0.0 && max_rpm < 20000.0) {
                    m->smc_fan_max_rpm[i] = max_rpm;
                }
            }
            if (count > 0) m->snap.fanMaxRPM = m->smc_fan_max_rpm[0];
            found = count > 0;
        }
    }
    if (found) {
        mm_setup_retry_record_success(&m->fan_setup_retry);
    } else {
        mm_setup_retry_record_failure(&m->fan_setup_retry, now);
    }
    return found;
}

static bool mm_open_smc(MMSystemMonitor *m) {
    if (m->smc_conn != 0) return true;
    io_service_t svc = IOServiceGetMatchingService(
        MM_IO_MAIN_PORT, IOServiceMatching("AppleSMC"));
    if (svc == 0) {
        os_log_info(mm_log(), "AppleSMC service unavailable; SMC sensors disabled");
        return false;
    }
    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self_, 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || conn == 0) {
        os_log_info(mm_log(), "AppleSMC open failed (%d); SMC sensors disabled", kr);
        return false;
    }
    m->smc_conn = conn;
    return true;
}

void mm_close_smc(MMSystemMonitor *m) {
    if (m->smc_conn != 0) IOServiceClose(m->smc_conn);
    m->smc_conn = 0;
    m->smc_fan_count = 0;
    m->smc_temp_key_count = 0;
    m->snap.hasFan = false;
    m->snap.fanRPM = 0.0;
    m->snap.hasSmcSystemPower = false;
    m->snap.smcSystemPowerW = 0.0;
    m->snap.hasAdapterPower = false;
    m->snap.adapterPowerW = 0.0;
}

// Open the SMC connection if needed, (re-)enumerate mapped temperature
// keys, and refresh fan discovery. Safe to call periodically. If the
// fundamental #KEY probe fails on an existing connection, the
// connection is reopened once: a recreated AppleSMC service across
// sleep/wake must not leave temperature/power dead until relaunch.
// Fan failure never closes the connection. Returns true when the
// required-for-display sensor set is covered.
bool mm_setup_smc(MMSystemMonitor *m) {
    if (!mm_open_smc(m)) return false;
    int mapped = mm_enumerate_smc_temp_keys(m);
    if (mapped < 0) {
        os_log_info(mm_log(), "SMC #KEY probe failed; reopening AppleSMC connection");
        mm_close_smc(m);
        if (!mm_open_smc(m)) return false;
        mapped = mm_enumerate_smc_temp_keys(m);
    }
    mm_setup_smc_fan(m);
    (void)mapped;
    return mm_sensor_setup_complete(m);
}

void mm_update_fan(MMSystemMonitor *m) {
    double now = mm_uptime_seconds();
    // Rediscover when no fan is known, and also when a previously
    // known fan stops answering (3 consecutive failed updates), so a
    // recreated fan service recovers without relaunch. Bounded by the
    // fan setup backoff; temperature/power are unaffected either way.
    bool rediscover = m->smc_conn != 0 &&
        (m->smc_fan_count <= 0 ||
         (m->fan_read_failures >= 3 &&
          now - m->last_fan_setup_uptime >= 30.0)) &&
        mm_setup_retry_due(&m->fan_setup_retry, now);
    if (rediscover) {
        mm_setup_smc_fan(m);
        if (m->smc_fan_count > 0) m->fan_read_failures = 0;
    }
    if (m->smc_conn == 0 || m->smc_fan_count <= 0) {
        m->snap.hasFan = false;
        m->snap.fanRPM = 0.0;
        mm_log_availability(&m->logged_fan_ok, false, "Fan speed");
        return;
    }
    bool found = false;
    double best_rpm = -1.0;
    double best_max = 0.0;
    for (int i = 0; i < m->smc_fan_count; i++) {
        char key[5] = { 'F', (char)('0' + i), 'A', 'c', '\0' };
        double rpm = 0.0;
        if (mm_smc_read_float(m->smc_conn, key, &rpm) && rpm >= 0.0 && rpm < 20000.0) {
            if (!found || rpm > best_rpm) {
                found = true;
                best_rpm = rpm;
                best_max = m->smc_fan_max_rpm[i];
            }
        }
    }
    if (found) {
        m->snap.hasFan = true;
        m->snap.fanRPM = best_rpm;
        m->snap.fanMaxRPM = best_max;
        m->fan_read_failures = 0;
    } else {
        m->snap.hasFan = false;
        m->snap.fanRPM = 0.0;
        m->fan_read_failures++;
    }
    mm_log_availability(&m->logged_fan_ok, m->snap.hasFan, "Fan speed");
}
