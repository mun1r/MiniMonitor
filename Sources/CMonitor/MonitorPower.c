#include "SystemMonitorInternal.h"

#include <ctype.h>
#include <dlfcn.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

static int mm_os_major_version(void) {
    char version[32] = "";
    size_t size = sizeof(version);
    if (sysctlbyname("kern.osproductversion", version, &size, NULL, 0) != 0) {
        return 0;
    }
    return atoi(version);
}

static CFNumberRef mm_cf_number_i64(int64_t value) {
    return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &value);
}

// One synthetic CLPC channel descriptor, in the shape IOReport expects in
// a subscription's channel array (protocol facts from macmon's CLPC
// discovery, MIT; see CoreHelpers.c). All aggregate reports are nJ.
static CFMutableDictionaryRef mm_make_clpc_channel(uint64_t driver_id,
                                                   uint64_t report_id,
                                                   const char *name) {
    CFStringRef name_ref = CFStringCreateWithCString(kCFAllocatorDefault, name,
                                                     kCFStringEncodingUTF8);
    CFNumberRef id_ref = mm_cf_number_i64((int64_t)report_id);
    // Simple integer, power category, one element.
    CFNumberRef type_ref = mm_cf_number_i64(1 | (2 << 16) | (1LL << 32));
    CFNumberRef unit_ref = mm_cf_number_i64((3LL << 56) | (118LL << 32));
    CFNumberRef driver_ref = mm_cf_number_i64((int64_t)driver_id);
    if (!name_ref || !id_ref || !type_ref || !unit_ref || !driver_ref) {
        if (name_ref) CFRelease(name_ref);
        if (id_ref) CFRelease(id_ref);
        if (type_ref) CFRelease(type_ref);
        if (unit_ref) CFRelease(unit_ref);
        if (driver_ref) CFRelease(driver_ref);
        return NULL;
    }
    const void *legend_values[3] = { id_ref, type_ref, name_ref };
    CFArrayRef legend = CFArrayCreate(kCFAllocatorDefault, legend_values, 3,
                                      &kCFTypeArrayCallBacks);
    CFMutableDictionaryRef info = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (info) CFDictionarySetValue(info, CFSTR("IOReportChannelUnit"), unit_ref);
    CFMutableDictionaryRef channel = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 6, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (channel && legend && info) {
        CFDictionarySetValue(channel, CFSTR("DriverID"), driver_ref);
        CFDictionarySetValue(channel, CFSTR("DriverName"), CFSTR("AppleCLPC"));
        CFDictionarySetValue(channel, CFSTR("IOReportGroupName"), CFSTR("CLPC"));
        CFDictionarySetValue(channel, CFSTR("IOReportSubGroupName"),
                             CFSTR("Energy Counters"));
        CFDictionarySetValue(channel, CFSTR("IOReportChannelInfo"), info);
        CFDictionarySetValue(channel, CFSTR("LegendChannel"), legend);
    } else if (channel) {
        CFRelease(channel);
        channel = NULL;
    }
    if (legend) CFRelease(legend);
    if (info) CFRelease(info);
    CFRelease(name_ref);
    CFRelease(id_ref);
    CFRelease(type_ref);
    CFRelease(unit_ref);
    CFRelease(driver_ref);
    return channel;
}

// Append this M4's CLPC aggregate channels to the desired subscription
// dictionary. Returns how many were appended. *out_expected_missing is
// true only when CLPC should exist on this machine (macOS 27, service
// absent/unreadable, or channel creation incomplete) so setup retry is
// worthwhile; an unknown CLPC driver bundle is not expected-missing,
// because recreating the subscription would never map its counters.
// The caller then relies on Energy Model plus the plausibility gate,
// never on guessed counters.
static int mm_append_clpc_channels(CFMutableDictionaryRef desired,
                                   bool *out_expected_missing) {
    if (out_expected_missing) *out_expected_missing = false;
    int os_major = mm_os_major_version();
    if (os_major != 27) return 0;
    CFMutableDictionaryRef matching = IOServiceMatching("AppleCLPC");
    if (!matching) {
        if (out_expected_missing) *out_expected_missing = true;
        return 0;
    }
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, matching, &iterator) !=
            KERN_SUCCESS ||
        iterator == 0) {
        if (out_expected_missing) *out_expected_missing = true;
        return 0;
    }
    static const char *const kNames[6] = {
        "CPU Energy", "GPU Energy", "ANE", "DRAM", "DCS", "Package Energy",
    };
    int appended = 0;
    bool saw_service = false;
    bool saw_unreadable_service = false;
    bool saw_mapped_driver = false;
    io_service_t service;
    while (appended == 0 && (service = IOIteratorNext(iterator)) != 0) {
        saw_service = true;
        uint64_t driver_id = 0;
        CFMutableDictionaryRef props = NULL;
        bool have_props =
            IORegistryEntryGetRegistryEntryID(service, &driver_id) == KERN_SUCCESS &&
            IORegistryEntryCreateCFProperties(service, &props,
                                              kCFAllocatorDefault, 0) == KERN_SUCCESS &&
            props != NULL;
        uint64_t ids[6];
        bool mapped = false;
        if (have_props) {
            CFStringRef bundle = (CFStringRef)CFDictionaryGetValue(
                props, CFSTR("CFBundleIdentifier"));
            char bundle_text[128] = "";
            if (bundle && CFGetTypeID(bundle) == CFStringGetTypeID() &&
                CFStringGetCString(bundle, bundle_text, sizeof(bundle_text),
                                   kCFStringEncodingUTF8)) {
                mapped = mm_clpc_m4_energy_ids(bundle_text, os_major, ids);
            }
        }
        if (!have_props) saw_unreadable_service = true;
        if (props) CFRelease(props);
        IOObjectRelease(service);
        if (!mapped) continue;
        saw_mapped_driver = true;

        CFArrayRef existing = (CFArrayRef)CFDictionaryGetValue(
            desired, CFSTR("IOReportChannels"));
        CFMutableArrayRef channels = NULL;
        if (existing && CFGetTypeID(existing) == CFArrayGetTypeID()) {
            channels = CFArrayCreateMutableCopy(kCFAllocatorDefault, 0, existing);
        } else {
            channels = CFArrayCreateMutable(kCFAllocatorDefault, 0,
                                            &kCFTypeArrayCallBacks);
        }
        if (!channels) break;
        for (int i = 0; i < 6; i++) {
            CFMutableDictionaryRef channel =
                mm_make_clpc_channel(driver_id, ids[i], kNames[i]);
            if (!channel) continue;
            CFArrayAppendValue(channels, channel);
            CFRelease(channel);
            appended++;
        }
        if (appended > 0) {
            CFDictionarySetValue(desired, CFSTR("IOReportChannels"), channels);
        }
        CFRelease(channels);
    }
    IOObjectRelease(iterator);
    if (out_expected_missing && appended < 6 &&
        (!saw_service || saw_unreadable_service || saw_mapped_driver)) {
        *out_expected_missing = true;
    }
    return appended;
}

void mm_clear_soc_power(MMSystemMonitor *m) {
    m->snap.hasSoCPackagePower = false;
    m->snap.socPackagePowerW = 0.0;
}


// MARK: - IOReport SoC power (desktop)

// Release the subscription, its channel dictionary, and the baseline
// sample exactly once, and clear the SoC snapshot so a recreated
// subscription never presents the old subscription's last value. The
// dlopen handle and resolved symbols are kept for the retry attempt;
// destroy releases the handle last. Ownership of the subscription and
// sample objects follows the private API's Create naming, as before.
void mm_teardown_ioreport(MMSystemMonitor *m) {
    if (m->ioreport_prev_sample) CFRelease(m->ioreport_prev_sample);
    m->ioreport_prev_sample = NULL;
    m->ioreport_prev_uptime = 0.0;
    if (m->ioreport_subbed_channels) CFRelease(m->ioreport_subbed_channels);
    m->ioreport_subbed_channels = NULL;
    if (m->ioreport_subscription) CFRelease((CFTypeRef)m->ioreport_subscription);
    m->ioreport_subscription = NULL;
    m->ioreport_has_clpc = false;
    m->ioreport_clpc_expected_missing = false;
    memset(m->ioreport_subscribed_clpc_saw, 0,
           sizeof(m->ioreport_subscribed_clpc_saw));
    memset(m->ioreport_subscribed_energy_saw, 0,
           sizeof(m->ioreport_subscribed_energy_saw));
    mm_clear_soc_power(m);
}

// Inspect the channels the subscription actually accepted. Desired
// channels that were dropped must not count as available: CLPC is
// present only when its required rails are in `subbed`, and a partial
// CLPC set is expected-missing so recreation is scheduled while a
// complete Energy Model fallback can still serve.
static void mm_inspect_subscribed_channels(MMSystemMonitor *m,
                                           CFMutableDictionaryRef subbed) {
    memset(m->ioreport_subscribed_clpc_saw, 0,
           sizeof(m->ioreport_subscribed_clpc_saw));
    memset(m->ioreport_subscribed_energy_saw, 0,
           sizeof(m->ioreport_subscribed_energy_saw));
    CFArrayRef items = (CFArrayRef)CFDictionaryGetValue(
        subbed, CFSTR("IOReportChannels"));
    if (!items || CFGetTypeID(items) != CFArrayGetTypeID()) return;
    CFIndex count = CFArrayGetCount(items);
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef channel =
            (CFDictionaryRef)CFArrayGetValueAtIndex(items, i);
        if (!channel || CFGetTypeID(channel) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFStringRef name_ref = m->ioreport_channel_name
            ? m->ioreport_channel_name(channel) : NULL;
        if (!name_ref || CFGetTypeID(name_ref) != CFStringGetTypeID()) {
            continue;
        }
        char name[128];
        if (!CFStringGetCString(name_ref, name, sizeof(name),
                                kCFStringEncodingUTF8)) {
            continue;
        }
        int kind = mm_ioreport_channel_kind(name);
        if (kind == 0) continue;
        CFStringRef group_ref = m->ioreport_channel_group
            ? m->ioreport_channel_group(channel)
            : (CFStringRef)CFDictionaryGetValue(
                  channel, CFSTR("IOReportGroupName"));
        bool is_clpc = group_ref &&
            CFGetTypeID(group_ref) == CFStringGetTypeID() &&
            CFStringCompare(group_ref, CFSTR("CLPC"), 0) ==
                kCFCompareEqualTo;
        if (kind >= 6 && !is_clpc) continue;
        if (is_clpc) {
            m->ioreport_subscribed_clpc_saw[kind] = true;
        } else {
            m->ioreport_subscribed_energy_saw[kind] = true;
        }
    }
}

static bool mm_ioreport_setup_complete(MMSystemMonitor *m) {
    if (!m->ioreport_subscription || !m->ioreport_subbed_channels ||
        m->ioreport_clpc_expected_missing) {
        return false;
    }
    return (mm_ioreport_breakdown_complete(
                m->ioreport_subscribed_clpc_saw) &&
            mm_ioreport_package_available(
                m->ioreport_subscribed_clpc_saw)) ||
           mm_ioreport_breakdown_complete(
               m->ioreport_subscribed_energy_saw);
}

// Create the IOReport subscription. Returns true when setup is
// complete: subscription live and CLPC present whenever it is expected
// on this machine. A subscription without expected CLPC is kept as an
// Energy Model fallback while mm_ensure_ioreport schedules recreation.
static bool mm_setup_ioreport(MMSystemMonitor *m) {
    if (m->ioreport_subscription && m->ioreport_subbed_channels) {
        return mm_ioreport_setup_complete(m);
    }
    if (!m->ioreport_lib) {
        m->ioreport_lib = dlopen("/usr/lib/libIOReport.dylib",
                                 RTLD_LAZY | RTLD_LOCAL);
        if (!m->ioreport_lib) {
            const char *err = dlerror();
            os_log_info(mm_log(), "libIOReport.dylib unavailable; SoC power disabled: %{public}s",
                        err ? err : "unknown");
            return false;
        }
    }
    void *lib = m->ioreport_lib;
    MMIOReportCopyChannelsInGroupFunc copy_channels =
        (MMIOReportCopyChannelsInGroupFunc)dlsym(lib, "IOReportCopyChannelsInGroup");
    MMIOReportCreateSubscriptionFunc create_subscription =
        (MMIOReportCreateSubscriptionFunc)dlsym(lib, "IOReportCreateSubscription");
    m->ioreport_create_samples =
        (MMIOReportCreateSamplesFunc)dlsym(lib, "IOReportCreateSamples");
    m->ioreport_create_samples_delta =
        (MMIOReportCreateSamplesDeltaFunc)dlsym(lib, "IOReportCreateSamplesDelta");
    m->ioreport_channel_name =
        (MMIOReportChannelGetStringFunc)dlsym(lib, "IOReportChannelGetChannelName");
    m->ioreport_channel_unit =
        (MMIOReportChannelGetStringFunc)dlsym(lib, "IOReportChannelGetUnitLabel");
    m->ioreport_channel_group =
        (MMIOReportChannelGetStringFunc)dlsym(lib, "IOReportChannelGetGroup");
    m->ioreport_simple_value =
        (MMIOReportSimpleGetIntegerValueFunc)dlsym(lib, "IOReportSimpleGetIntegerValue");
    if (!copy_channels || !create_subscription || !m->ioreport_create_samples ||
        !m->ioreport_create_samples_delta || !m->ioreport_channel_name ||
        !m->ioreport_channel_unit || !m->ioreport_simple_value) {
        os_log_info(mm_log(), "IOReport symbols missing; SoC power disabled");
        return false;
    }
    CFDictionaryRef channels = copy_channels(CFSTR("Energy Model"), NULL, 0, 0, 0);
    if (!channels) {
        os_log_info(mm_log(), "IOReport Energy Model group unavailable");
        return false;
    }
    CFMutableDictionaryRef desired =
        CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, channels);
    CFRelease(channels);
    if (!desired) return false;
    bool clpc_expected_missing = false;
    int clpc_appended = mm_append_clpc_channels(desired,
                                                &clpc_expected_missing);
    m->ioreport_has_clpc = clpc_appended > 0;
    m->ioreport_clpc_expected_missing = clpc_expected_missing;
    os_log_info(mm_log(), "SoC power source: %{public}s",
                m->ioreport_has_clpc ? "AppleCLPC aggregate reports (macOS 27)"
                                     : "IOReport Energy Model");
    CFMutableDictionaryRef subbed = NULL;
    void *subscription = create_subscription(NULL, desired, &subbed, 0, NULL);
    CFRelease(desired);
    if (!subscription || !subbed) {
        if (subbed) CFRelease(subbed);
        if (subscription) CFRelease((CFTypeRef)subscription);
        os_log_info(mm_log(), "IOReportCreateSubscription failed");
        m->ioreport_has_clpc = false;
        m->ioreport_clpc_expected_missing = false;
        return false;
    }
    m->ioreport_subscription = subscription;
    m->ioreport_subbed_channels = subbed;
    mm_inspect_subscribed_channels(m, subbed);
    bool clpc_subscribed_complete =
        mm_ioreport_breakdown_complete(m->ioreport_subscribed_clpc_saw) &&
        mm_ioreport_package_available(m->ioreport_subscribed_clpc_saw);
    m->ioreport_has_clpc = clpc_subscribed_complete;
    if (clpc_appended > 0 && !clpc_subscribed_complete) {
        // Desired CLPC channels were dropped/partial in `subbed`:
        // schedule recreation; a complete Energy Model set may serve
        // in the meantime and is not blocked by partial CLPC.
        m->ioreport_clpc_expected_missing = true;
    }
    os_log_info(mm_log(), "SoC power subscribed source: %{public}s",
                clpc_subscribed_complete
                    ? "AppleCLPC aggregate reports (macOS 27)"
                    : "IOReport Energy Model");
    // Prime the baseline so the first power update has a delta. If
    // priming fails, the first update establishes the baseline and
    // reports unavailable; it never invents a delta from setup time.
    double read_begin = mm_uptime_seconds();
    m->ioreport_prev_sample = m->ioreport_create_samples(subscription, subbed, NULL);
    m->ioreport_prev_uptime = m->ioreport_prev_sample
        ? mm_sample_midpoint(read_begin, mm_uptime_seconds()) : 0.0;
    return mm_ioreport_setup_complete(m);
}

// Ensure a usable subscription exists, retrying failed/incomplete
// setup with bounded backoff. Returns true when a subscription exists
// (possibly Energy-Model-only while CLPC recreation is pending).
bool mm_ensure_ioreport(MMSystemMonitor *m, double now_uptime) {
    if (mm_ioreport_setup_complete(m)) return true;
    if (!mm_setup_retry_due(&m->ioreport_setup_retry, now_uptime)) {
        return m->ioreport_subscription != NULL &&
               m->ioreport_subbed_channels != NULL;
    }
    if (m->ioreport_subscription || m->ioreport_subbed_channels) {
        // Incomplete subscription (expected CLPC missing): recreate it
        // rather than keeping a fallback that can never gain CLPC.
        mm_teardown_ioreport(m);
    }
    if (mm_setup_ioreport(m)) {
        mm_setup_retry_record_success(&m->ioreport_setup_retry);
    } else {
        mm_setup_retry_record_failure(&m->ioreport_setup_retry, now_uptime);
    }
    return m->ioreport_subscription != NULL &&
           m->ioreport_subbed_channels != NULL;
}

// A sample/delta/plausibility failure clears the SoC snapshot. Three
// consecutive failures (or the first failed post-wake delta) tear the
// subscription down and schedule recreation with backoff; a single
// counter reset does not churn the subscription.
static void mm_ioreport_note_sample_failure(MMSystemMonitor *m,
                                            double now_uptime) {
    mm_clear_soc_power(m);
    m->ioreport_sample_failures++;
    bool recreate = m->ioreport_wake_recovery_pending ||
                    m->ioreport_sample_failures >= 3;
    bool wake = m->ioreport_wake_recovery_pending;
    m->ioreport_wake_recovery_pending = false;
    if (!recreate) return;
    os_log_info(mm_log(), "Recreating IOReport subscription after failed samples");
    mm_teardown_ioreport(m);
    m->ioreport_sample_failures = 0;
    if (wake) {
        // Prompt post-wake recreation on the next power update.
        mm_setup_retry_force_due(&m->ioreport_setup_retry);
    } else {
        mm_setup_retry_record_failure(&m->ioreport_setup_retry, now_uptime);
    }
}

static void mm_update_ioreport_power(MMSystemMonitor *m) {
    if (!m->ioreport_subscription || !m->ioreport_subbed_channels) {
        mm_clear_soc_power(m);
        return;
    }
    double now = mm_uptime_seconds();
    if (m->ioreport_prev_sample) {
        double elapsed_pre = now - m->ioreport_prev_uptime;
        // Keep the existing baseline when called again within 0.5s (e.g. first
        // launch sample or immediate popover click) instead of starving deltas.
        if (elapsed_pre >= 0.0 && elapsed_pre < 0.5) return;
    }

    double read_begin = mm_uptime_seconds();
    CFDictionaryRef sample =
        m->ioreport_create_samples(m->ioreport_subscription,
                                   m->ioreport_subbed_channels, NULL);
    now = mm_sample_midpoint(read_begin, mm_uptime_seconds());
    if (!sample) {
        mm_ioreport_note_sample_failure(m, now);
        return;
    }
    if (!m->ioreport_prev_sample) {
        m->ioreport_prev_sample = sample;
        m->ioreport_prev_uptime = now;
        mm_clear_soc_power(m);
        return;
    }
    double elapsed = now - m->ioreport_prev_uptime;
    if (!isfinite(elapsed) || elapsed < 0.5 || elapsed > 60.0) {
        CFRelease(m->ioreport_prev_sample);
        m->ioreport_prev_sample = sample;
        m->ioreport_prev_uptime = now;
        mm_clear_soc_power(m);
        return;
    }
    CFDictionaryRef delta =
        m->ioreport_create_samples_delta(m->ioreport_prev_sample, sample, NULL);
    CFRelease(m->ioreport_prev_sample);
    m->ioreport_prev_sample = sample;
    m->ioreport_prev_uptime = now;
    if (!delta) {
        mm_ioreport_note_sample_failure(m, now);
        return;
    }

    // CLPC and Energy Model channels share display names ("CPU Energy"
    // etc.), so accumulate them separately by group and prefer CLPC: on
    // macOS 27 the Energy Model mJ rails are frozen for unentitled readers
    // while its nJ GPU rail stays live, which is exactly the misleading
    // 0.00 W CPU beside a live GPU this separation exists to avoid.
    // Kind indices match mm_ioreport_channel_kind (1 CPU, 2 GPU, 3 ANE,
    // 4 DRAM, 5 GPU fallback, 6 package, 7 DCS).
    double energy_j[8] = {0};
    double clpc_j[8] = {0};
    bool energy_saw[8] = {false};
    bool clpc_saw[8] = {false};
    bool invalid = false;
    // Exact duplicate name+group channels would double-count a rail;
    // distinct cluster rails (different names) may legitimately sum.
    char seen_names[64][128];
    bool seen_clpc[64] = {false};
    int seen_count = 0;
    bool subscribed_known = false;
    for (int k = 1; k < 8; k++) {
        if (m->ioreport_subscribed_clpc_saw[k] ||
            m->ioreport_subscribed_energy_saw[k]) {
            subscribed_known = true;
        }
    }
    CFArrayRef items = (CFArrayRef)CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
    if (!items || CFGetTypeID(items) != CFArrayGetTypeID()) {
        invalid = true;
    } else {
        CFIndex count = CFArrayGetCount(items);
        for (CFIndex i = 0; i < count; i++) {
            CFDictionaryRef channel = (CFDictionaryRef)CFArrayGetValueAtIndex(items, i);
            if (!channel || CFGetTypeID(channel) != CFDictionaryGetTypeID()) {
                invalid = true;
                continue;
            }
            CFStringRef name_ref = m->ioreport_channel_name(channel);
            if (!name_ref || CFGetTypeID(name_ref) != CFStringGetTypeID()) {
                invalid = true;
                continue;
            }
            char name[128];
            if (!CFStringGetCString(name_ref, name, sizeof(name), kCFStringEncodingUTF8)) {
                invalid = true;
                continue;
            }
            int kind = mm_ioreport_channel_kind(name);
            if (kind == 0) continue;
            CFStringRef group_ref = m->ioreport_channel_group
                ? m->ioreport_channel_group(channel)
                : (CFStringRef)CFDictionaryGetValue(channel,
                                                    CFSTR("IOReportGroupName"));
            if (group_ref &&
                CFGetTypeID(group_ref) != CFStringGetTypeID()) {
                invalid = true;
                continue;
            }
            bool is_clpc = group_ref &&
                CFStringCompare(group_ref, CFSTR("CLPC"), 0) == kCFCompareEqualTo;
            // Package/DCS are CLPC aggregate reports we named ourselves;
            // a same-named Energy Model rail has unproven semantics.
            if (kind >= 6 && !is_clpc) continue;
            if (subscribed_known &&
                !(is_clpc ? m->ioreport_subscribed_clpc_saw[kind]
                          : m->ioreport_subscribed_energy_saw[kind])) {
                invalid = true;
                continue;
            }
            bool duplicate = false;
            for (int d = 0; d < seen_count; d++) {
                if (seen_clpc[d] == is_clpc &&
                    strcmp(seen_names[d], name) == 0) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate || seen_count >= 64) {
                invalid = true;
                continue;
            }
            strncpy(seen_names[seen_count], name,
                    sizeof(seen_names[seen_count]) - 1);
            seen_names[seen_count][sizeof(seen_names[seen_count]) - 1] = '\0';
            seen_clpc[seen_count] = is_clpc;
            seen_count++;

            char unit[32] = "";
            CFStringRef unit_ref = m->ioreport_channel_unit(channel);
            if (!unit_ref || CFGetTypeID(unit_ref) != CFStringGetTypeID() ||
                !CFStringGetCString(unit_ref, unit, sizeof(unit),
                                    kCFStringEncodingUTF8)) {
                invalid = true;
                continue;
            }
            size_t ulen = strlen(unit);
            while (ulen > 0 && isspace((unsigned char)unit[ulen - 1])) {
                unit[--ulen] = '\0';
            }
            double scale = mm_energy_unit_scale(unit);
            if (scale < 0.0) {
                // Unknown unit: never guess a scale.
                invalid = true;
                continue;
            }
            int64_t raw = m->ioreport_simple_value(channel, 0);
            if (raw < 0) {
                invalid = true;
                continue;
            }
            double joules = (double)raw * scale;
            if (is_clpc) {
                clpc_j[kind] += joules;
                clpc_saw[kind] = true;
            } else {
                energy_j[kind] += joules;
                energy_saw[kind] = true;
            }
        }
    }
    CFRelease(delta);

    // Source selection: a complete CLPC breakdown first, then a
    // complete Energy Model breakdown (partial CLPC must not block a
    // complete fallback), then a CLPC package-only reading with
    // per-component availability. Missing components are unavailable,
    // never invented as 0 W.
    typedef struct {
        const double *joules;
        const bool *saw;
    } MMSourceChoice;
    MMSourceChoice choice = {NULL, NULL};
    const double *candidate_j[2] = {clpc_j, energy_j};
    const bool *candidate_saw[2] = {clpc_saw, energy_saw};
    for (int c = 0; c < 2 && !choice.joules; c++) {
        const double *j = candidate_j[c];
        const bool *saw = candidate_saw[c];
        if (!mm_ioreport_breakdown_complete(saw)) continue;
        double cpu_w = j[1] / elapsed;
        double gpu_w = (saw[2] ? j[2] : j[5]) / elapsed;
        double ane_w = j[3] / elapsed;
        double dram_w = j[4] / elapsed;
        bool has_package = saw[6];
        double package_w = has_package
            ? j[6] / elapsed : cpu_w + gpu_w + ane_w + dram_w;
        if (mm_soc_power_sample_is_plausible(cpu_w, gpu_w, ane_w, dram_w,
                                             package_w, has_package,
                                             elapsed)) {
            choice.joules = j;
            choice.saw = saw;
        }
    }
    if (!choice.joules && mm_ioreport_package_available(clpc_saw)) {
        double package_w = clpc_j[6] / elapsed;
        if (isfinite(package_w) && package_w > 0.01 && package_w <= 80.0) {
            choice.joules = clpc_j;
            choice.saw = clpc_saw;
        }
    }
    if (invalid || !choice.joules) {
        mm_ioreport_note_sample_failure(m, now);
        return;
    }
    const double *src_j = choice.joules;
    const bool *src_saw = choice.saw;
    double cpu_w = src_saw[1] ? src_j[1] / elapsed : 0.0;
    double gpu_w = src_saw[2] ? src_j[2] / elapsed
                   : src_saw[5] ? src_j[5] / elapsed : 0.0;
    double ane_w = src_saw[3] ? src_j[3] / elapsed : 0.0;
    double dram_w = src_saw[4] ? src_j[4] / elapsed : 0.0;
    double package_w = src_saw[6] ? src_j[6] / elapsed
                                   : cpu_w + gpu_w + ane_w + dram_w;
    m->ioreport_sample_failures = 0;
    m->ioreport_wake_recovery_pending = false;
    if (!m->ioreport_clpc_expected_missing) {
        mm_setup_retry_record_success(&m->ioreport_setup_retry);
    }
    mm_clear_soc_power(m);
    m->snap.hasSoCPackagePower = true;
    m->snap.socPackagePowerW = package_w;
}

// MARK: - Minimal AppleSMC client (total system/adapter power only)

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

static bool mm_smc_read_key(io_connect_t conn, const char key_str[4],
                            MMSMCKeyData *out_data) {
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

static bool mm_smc_read_float(io_connect_t conn, const char key_str[4],
                              double *out_val) {
    MMSMCKeyData data;
    if (!mm_smc_read_key(conn, key_str, &data)) return false;
    return mm_smc_decode_value(data.keyInfo.dataType, data.bytes,
                               data.keyInfo.dataSize, out_val);
}

bool mm_open_smc(MMSystemMonitor *m) {
    if (!m) return false;
    if (m->smc_conn != 0) return true;
    io_service_t svc = IOServiceGetMatchingService(
        MM_IO_MAIN_PORT, IOServiceMatching("AppleSMC"));
    if (svc == 0) {
        os_log_info(mm_log(), "AppleSMC service unavailable; SMC power disabled");
        return false;
    }
    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self_, 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || conn == 0) {
        os_log_info(mm_log(), "AppleSMC open failed (%d); SMC power disabled", kr);
        return false;
    }
    m->smc_conn = conn;
    return true;
}

static void mm_close_smc(MMSystemMonitor *m) {
    if (!m) return;
    if (m->smc_conn != 0) IOServiceClose(m->smc_conn);
    m->smc_conn = 0;
    m->snap.hasSmcSystemPower = false;
    m->snap.smcSystemPowerW = 0.0;
    m->snap.hasAdapterPower = false;
    m->snap.adapterPowerW = 0.0;
}

static bool mm_read_smc_power(MMSystemMonitor *m) {
    bool any = false;
    double pstr = 0.0;
    if (m->smc_conn != 0 &&
        mm_smc_read_float(m->smc_conn, "PSTR", &pstr) &&
        pstr > 0.0 && pstr < 500.0) {
        m->snap.hasSmcSystemPower = true;
        m->snap.smcSystemPowerW = pstr;
        any = true;
    } else {
        m->snap.hasSmcSystemPower = false;
        m->snap.smcSystemPowerW = 0.0;
    }
    double pdtr = 0.0;
    bool got_adapter = m->smc_conn != 0 &&
        ((mm_smc_read_float(m->smc_conn, "PDTR", &pdtr) && pdtr > 0.0 && pdtr < 500.0) ||
         (mm_smc_read_float(m->smc_conn, "PD0R", &pdtr) && pdtr > 0.0 && pdtr < 500.0));
    if (got_adapter) {
        m->snap.hasAdapterPower = true;
        m->snap.adapterPowerW = pdtr;
        any = true;
    } else {
        m->snap.hasAdapterPower = false;
        m->snap.adapterPowerW = 0.0;
    }
    return any;
}

void mm_update_power(MMSystemMonitor *m) {
    double now = mm_uptime_seconds();
    mm_ensure_ioreport(m, now);
    mm_update_ioreport_power(m);

    if (m->smc_conn == 0) {
        if (mm_setup_retry_due(&m->smc_reopen_retry, now)) {
            if (mm_open_smc(m) && mm_read_smc_power(m)) {
                mm_setup_retry_record_success(&m->smc_reopen_retry);
            } else {
                mm_setup_retry_record_failure(&m->smc_reopen_retry, now);
            }
        } else {
            mm_read_smc_power(m);
        }
        m->smc_power_failures = 0;
    } else if (mm_read_smc_power(m)) {
        m->smc_power_failures = 0;
        mm_setup_retry_record_success(&m->smc_reopen_retry);
    } else {
        m->smc_power_failures++;
        if (m->smc_power_failures >= 3 &&
            mm_setup_retry_due(&m->smc_reopen_retry, now)) {
            MMSMCKeyData probe;
            bool connection_alive =
                mm_smc_read_key(m->smc_conn, "#KEY", &probe) &&
                probe.keyInfo.dataSize >= 4;
            if (connection_alive) {
                m->smc_power_failures = 0;
            } else {
                os_log_info(mm_log(),
                            "SMC power and #KEY probe failed; reopening AppleSMC connection");
                mm_close_smc(m);
                bool reopened = mm_open_smc(m);
                bool power_any = mm_read_smc_power(m);
                if (reopened && power_any) {
                    mm_setup_retry_record_success(&m->smc_reopen_retry);
                } else {
                    mm_setup_retry_record_failure(&m->smc_reopen_retry, now);
                }
                m->smc_power_failures = 0;
            }
        }
    }
    mm_log_availability(&m->logged_power_ok, m->snap.hasSoCPackagePower || m->snap.hasSmcSystemPower, "Power");
}

// Record one power-history point for an actual power update. Callers
// invoke this only when mm_update_power() just ran on a history-bearing
// sample (launch/wake or the scheduled 5-6 s power cadence), never on
// every 2 s UI tick and never for the popover-open force refresh
// (push_history == false), so points are not duplicated 2-3x and the
// off-cadence refresh does not advance the relock failure count.
void mm_record_power_history(MMSystemMonitor *m) {
    MMPowerHistoryDecision decision = mm_power_history_state_update(
        &m->power_history_state, true,
        m->snap.hasSmcSystemPower, m->snap.smcSystemPowerW,
        m->snap.hasSoCPackagePower, m->snap.socPackagePowerW);
    if (decision.clear_history) {
        // Relock: old-source points are dropped, not relabeled.
        m->snap.powerHistoryCount = 0;
        for (int i = 0; i < MM_HISTORY_LEN; i++) {
            m->snap.powerHistoryThermalStates[i] = -1;
        }
    }
    m->snap.powerHistorySource = decision.source;
    if (decision.push_point) {
        int before = m->snap.powerHistoryCount;
        mm_history_push(m->snap.powerHistory, &m->snap.powerHistoryCount,
                        decision.value);
        if (before >= MM_HISTORY_LEN) {
            memmove(m->snap.powerHistoryThermalStates,
                    m->snap.powerHistoryThermalStates + 1,
                    (MM_HISTORY_LEN - 1) * sizeof(int));
        }
        int idx = m->snap.powerHistoryCount - 1;
        if (idx >= 0) {
            m->snap.powerHistoryThermalStates[idx] =
                isfinite(decision.value) ? m->current_thermal_state : -1;
        }
    }
}
