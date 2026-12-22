#include "SystemMonitor.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOBlockStorageDriver.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <ifaddrs.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <net/if.h>
#include <net/route.h>
#include <netdb.h>
#include <os/log.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

// Apple NVMe SMART user-client UUIDs & 512-byte NVMe SMART log page ABI
#define MM_NVME_SMART_USER_CLIENT_TYPE_ID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, \
    0xB1, 0x0B, 0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F)
#define MM_NVME_SMART_INTERFACE_ID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF, \
    0xBF, 0x95, 0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6)

#pragma pack(push, 1)
typedef struct {
    uint8_t  CRITICAL_WARNING;
    uint16_t TEMPERATURE;
    uint8_t  AVAILABLE_SPARE;
    uint8_t  AVAILABLE_SPARE_THRESHOLD;
    uint8_t  PERCENTAGE_USED;
    uint8_t  RESERVED1[26];
    uint64_t DATA_UNITS_READ[2];
    uint64_t DATA_UNITS_WRITTEN[2];
    uint64_t HOST_READ_COMMANDS[2];
    uint64_t HOST_WRITE_COMMANDS[2];
    uint64_t CONTROLLER_BUSY_TIME[2];
    uint64_t POWER_CYCLES[2];
    uint64_t POWER_ON_HOURS[2];
    uint64_t UNSAFE_SHUTDOWNS[2];
    uint64_t MEDIA_ERRORS[2];
    uint64_t NUM_ERROR_INFO_LOG_ENTRIES[2];
    uint8_t  RESERVED2[320];
} MMNVMeSMARTData;
#pragma pack(pop)

_Static_assert(sizeof(MMNVMeSMARTData) == 512, "NVMe SMART data struct must be 512 bytes");

typedef struct {
    IUNKNOWN_C_GUTS;
    UInt16 version;
    UInt16 revision;
    IOReturn (*SMARTReadData)(void *interface, MMNVMeSMARTData *data);
} MMIONVMeSMARTInterface;

#ifdef kIOMainPortDefault
#define MM_IO_MAIN_PORT kIOMainPortDefault
#else
#define MM_IO_MAIN_PORT MACH_PORT_NULL
#endif

// Subsystem logger so Console.app can filter without text search.
static os_log_t mm_log(void) {
    static os_log_t log = NULL;
    if (!log) log = os_log_create("com.local.MiniMonitor", "sampler");
    return log;
}

// Log availability transitions once per change, so a sensor that stops
// answering mid-run leaves a trace instead of silently vanishing from UI.
static void mm_log_availability(bool *prev, bool now, const char *what) {
    if (*prev == now) return;
    *prev = now;
    os_log_info(mm_log(), "%{public}s %{public}s", what,
                now ? "available" : "unavailable");
}

#define MM_MAX_NET_IFACES 64
#define MM_MAX_SMC_TEMP_KEYS 128
#define MM_MAX_PMU_TDIE      14
#define MM_MAX_PMU2_TDIE     10
#define MM_TEMP_SMOOTH_SAMPLES 16

// AppleSMC user-client ABI (80 bytes, selector kSMCHandleYPCEvent = 2)
typedef struct {
    char     major;
    char     minor;
    char     build;
    char     reserved[1];
    uint16_t release;
} MMSMCVers;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} MMSMCPLimitData;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} MMSMCKeyInfo;

typedef struct {
    uint32_t        key;
    MMSMCVers       vers;
    MMSMCPLimitData pLimitData;
    MMSMCKeyInfo    keyInfo;
    uint8_t         result;
    uint8_t         status;
    uint8_t         data8;
    uint32_t        data32;
    uint8_t         bytes[32];
} MMSMCKeyData;

_Static_assert(sizeof(MMSMCKeyData) == 80, "AppleSMC key data struct must be 80 bytes");

typedef CFTypeRef (*MMIOHIDCreateFunc)(CFAllocatorRef);
typedef void (*MMIOHIDSetMatchingFunc)(CFTypeRef, CFDictionaryRef);
typedef CFArrayRef (*MMIOHIDCopyServicesFunc)(CFTypeRef);
typedef CFTypeRef (*MMIOHIDCopyPropertyFunc)(CFTypeRef, CFStringRef);
typedef CFTypeRef (*MMIOHIDCopyEventFunc)(CFTypeRef, int64_t, int32_t, int64_t);
typedef double (*MMIOHIDGetFloatValueFunc)(CFTypeRef, uint32_t);

// Private IOReport (libIOReport.dylib), resolved with dlopen/dlsym like the
// IOHID temperature client, so a future macOS removing it degrades to
// "power unavailable" instead of a launch failure. Energy is cumulative,
// so power is delta-energy / delta-time. On macOS 27 the named
// "Energy Model" mJ rails stop updating for unentitled readers (see
// CoreHelpers.c), so on this M4 the live source is the AppleCLPC driver's
// aggregate energy reports, subscribed alongside Energy Model and told
// apart by their "CLPC" group; Energy Model remains the fallback.
typedef CFDictionaryRef (*MMIOReportCopyChannelsInGroupFunc)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
typedef void *(*MMIOReportCreateSubscriptionFunc)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
typedef CFDictionaryRef (*MMIOReportCreateSamplesFunc)(void *, CFMutableDictionaryRef, CFTypeRef);
typedef CFDictionaryRef (*MMIOReportCreateSamplesDeltaFunc)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
typedef CFStringRef (*MMIOReportChannelGetStringFunc)(CFDictionaryRef);
typedef int64_t (*MMIOReportSimpleGetIntegerValueFunc)(CFDictionaryRef, int32_t);

typedef struct {
    uint16_t index;
    char     name[IFNAMSIZ];
    bool     is_physical;
    bool     has_prev;
    bool     seen_this_tick;
    uint64_t prev_in;
    uint64_t prev_out;
    uint64_t curr_in;
    uint64_t curr_out;
    uint64_t baudrate;
    double   last_seen_uptime;
} MMNetIfaceEntry;

typedef struct {
    pid_t    pid;
    uint64_t start_abstime;
    uint64_t total_mach_time;
    uint32_t gen;
    char     name[MM_PROC_NAME_MAX];
} MMProcEntry;

// One mapped SMC temperature key with its cached key-info, so periodic
// reads need only the ReadKey command instead of GetKeyInfo + ReadKey.
typedef struct {
    char     key[5];
    uint32_t data_type;
    uint32_t data_size;
    int      group;
} MMSMCTempKey;

// Trailing-mean state for one hotspot card. Reset whenever the reading's
// source changes so fallback values never blend with primary ones.
typedef struct {
    double times[MM_TEMP_SMOOTH_SAMPLES];
    double values[MM_TEMP_SMOOTH_SAMPLES];
    int    count;
    int    source;
} MMTempSmoother;

struct MMSystemMonitor {
    MMMonitorSnapshot snap;

    mach_port_t host_port;
    double      vm_page_size;
    bool        vm_page_size_known;
    uint64_t    physical_memory_bytes;
    bool        is_root;
    uint32_t    current_uid;

    // CPU previous ticks
    processor_info_array_t prev_cpu_info;
    mach_msg_type_number_t prev_cpu_info_count;

    // Network (64-bit NET_RT_IFLIST2)
    uint8_t        *net_sysctl_buf;
    size_t          net_sysctl_cap;
    MMNetIfaceEntry net_ifaces[MM_MAX_NET_IFACES];
    int             net_iface_count;
    MMNetworkState  network_state;
    double          last_net_uptime;
    double          last_ip_uptime;

    // Optional process hash table (only allocated/used when drawer is opened)
    MMProcEntry *proc_table;
    size_t       proc_table_cap;
    size_t       proc_table_used;
    uint32_t     proc_gen;
    pid_t       *pids_buf;
    size_t       pids_buf_cap;
    uint64_t     last_proc_mach_time;
    double       last_proc_uptime;

    // Throttling timestamps (monotonic CLOCK_UPTIME_RAW)
    uint64_t light_tick_count;
    double   last_cpu_uptime;
    double   last_disk_uptime;
    double   last_smart_uptime;
    double   last_power_uptime;
    double   last_temp_uptime;
    double   last_sensor_setup_uptime;
    double   last_fan_setup_uptime;
    double   last_gpu_retry_uptime;
    // Bounded-backoff retry state for setup that can fail transiently
    // at launch/wake (sensor enumeration, IOReport subscription, SMC
    // reopen, fan discovery). Healthy subsystems are not churned.
    MMSetupRetryState sensor_setup_retry;
    MMSetupRetryState ioreport_setup_retry;
    MMSetupRetryState smc_reopen_retry;
    MMSetupRetryState fan_setup_retry;
    MMSetupRetryState gpu_retry;
    int               current_thermal_state;
    int               hid_enumerate_failures;
    bool              hid_wake_recovery_pending;
    int               smc_power_failures;
    int               fan_read_failures;
    MMInterfaceTypeCache interface_type_cache;

    // Disk live I/O per-driver state (session baselines captured at launch
    // for drives present then; later drives baseline at first sight).
    MMDiskIOState disk_io_state;

    // Locked power-history source + consecutive-failure count for relock
    // (pure state in CoreHelpers.c; snapshot exposes the source).
    MMPowerHistoryState power_history_state;

    // Cached IOKit services
    io_service_t gpu_service;
    io_connect_t smc_conn;
    int          smc_fan_count;
    bool         logged_temp_ok;
    bool         logged_fan_ok;
    bool         logged_gpu_ok;
    bool         logged_power_ok;
    double       smc_fan_max_rpm[10];

    // Cached temperature sensors (exact-match mapping, see CoreHelpers.c).
    // IOHID: PMU tdie (SoC/PMU die), PMU2 tdie (separate family), NAND.
    // SMC: mapped T* keys enumerated via #KEY + key-by-index, info cached.
    void                    *hid_lib;
    CFTypeRef                hid_client;
    MMIOHIDCopyServicesFunc  hid_copy_services;
    MMIOHIDCopyPropertyFunc  hid_copy_property;
    MMIOHIDCopyEventFunc     hid_copy_event;
    MMIOHIDGetFloatValueFunc hid_get_float_value;
    CFTypeRef                pmu_tdie_services[MM_MAX_PMU_TDIE];
    int                      pmu_tdie_count;
    CFTypeRef                pmu2_tdie_services[MM_MAX_PMU2_TDIE];
    int                      pmu2_tdie_count;
    CFTypeRef                nand_service;
    MMSMCTempKey             smc_temp_keys[MM_MAX_SMC_TEMP_KEYS];
    int                      smc_temp_key_count;
    MMTempSmoother           p_hotspot_smooth;
    MMTempSmoother           e_hotspot_smooth;
    MMTempSmoother           gpu_hotspot_smooth;
    MMTempSmoother           p_rep_smooth;

    // IOReport Energy Model subscription (SoC power on desktop)
    void                                  *ioreport_lib;
    void                                  *ioreport_subscription;
    CFMutableDictionaryRef                 ioreport_subbed_channels;
    CFDictionaryRef                        ioreport_prev_sample;
    double                                 ioreport_prev_uptime;
    MMIOReportCreateSamplesFunc            ioreport_create_samples;
    MMIOReportCreateSamplesDeltaFunc       ioreport_create_samples_delta;
    MMIOReportChannelGetStringFunc         ioreport_channel_name;
    MMIOReportChannelGetStringFunc         ioreport_channel_unit;
    MMIOReportChannelGetStringFunc         ioreport_channel_group;
    bool                                   ioreport_has_clpc;
    bool                                   ioreport_clpc_expected_missing;
    // Channel kinds actually present in the subscribed dictionary,
    // by source (index = mm_ioreport_channel_kind). Desired channels
    // that the subscription dropped must not count as available.
    bool                                   ioreport_subscribed_clpc_saw[8];
    bool                                   ioreport_subscribed_energy_saw[8];
    int                                    ioreport_sample_failures;
    bool                                   ioreport_wake_recovery_pending;
    MMIOReportSimpleGetIntegerValueFunc    ioreport_simple_value;
};

static inline double mm_uptime_seconds(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static bool mm_is_physical_iface(const char *name) {
    return (strncmp(name, "en", 2) == 0) || (strncmp(name, "pdp_ip", 6) == 0);
}

static void mm_temp_reading_clear(MMTempReading *reading, int expected) {
    reading->available = false;
    reading->celsius = 0.0;
    reading->rawCelsius = 0.0;
    reading->validCount = 0;
    reading->expectedCount = expected;
    reading->source = MM_TEMP_SOURCE_NONE;
}

static void mm_clear_temp_readings(MMSystemMonitor *m) {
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

static void mm_clear_temp_smoothers(MMSystemMonitor *m) {
    memset(&m->p_hotspot_smooth, 0, sizeof(m->p_hotspot_smooth));
    memset(&m->e_hotspot_smooth, 0, sizeof(m->e_hotspot_smooth));
    memset(&m->gpu_hotspot_smooth, 0, sizeof(m->gpu_hotspot_smooth));
    memset(&m->p_rep_smooth, 0, sizeof(m->p_rep_smooth));
}

static bool mm_cfnumber_to_double(CFTypeRef ref, double *out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)ref, kCFNumberDoubleType, out);
}

static bool mm_cfnumber_to_int64(CFTypeRef ref, int64_t *out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, out);
}

// Copy a CFString into a fixed buffer, truncating on a UTF-8 boundary and
// trimming surrounding spaces (registry model strings are space-padded).
// False (buffer emptied) for non-strings and empty/blank values.
static bool mm_copy_cfstring(CFTypeRef ref, char *out, size_t cap) {
    if (!out || cap == 0) return false;
    out[0] = '\0';
    if (!ref || CFGetTypeID(ref) != CFStringGetTypeID()) return false;
    CFStringRef str = (CFStringRef)ref;
    CFIndex used = 0;
    CFIndex converted = CFStringGetBytes(
        str, CFRangeMake(0, CFStringGetLength(str)), kCFStringEncodingUTF8,
        0, false, (UInt8 *)out, (CFIndex)cap - 1, &used);
    if (converted <= 0 || used <= 0) {
        out[0] = '\0';
        return false;
    }
    out[used] = '\0';
    char *start = out;
    while (*start == ' ') start++;
    char *end = start + strlen(start);
    while (end > start && end[-1] == ' ') end--;
    *end = '\0';
    if (start != out) memmove(out, start, strlen(start) + 1);
    return out[0] != '\0';
}

static bool mm_cfstring_equals(CFTypeRef ref, CFStringRef expected) {
    return ref && CFGetTypeID(ref) == CFStringGetTypeID() &&
           CFStringCompare((CFStringRef)ref, expected, 0) ==
               kCFCompareEqualTo;
}

static bool mm_read_gpu_usage(io_service_t service, double *out_usage) {
    if (service == 0 || !out_usage) return false;

    CFTypeRef prop = IORegistryEntryCreateCFProperty(
        service, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
    if (!prop) return false;

    bool found = false;
    if (CFGetTypeID(prop) == CFDictionaryGetTypeID()) {
        CFDictionaryRef dict = (CFDictionaryRef)prop;
        double value = 0.0;
        if (mm_cfnumber_to_double(
                CFDictionaryGetValue(dict, CFSTR("Device Utilization %")), &value) &&
            isfinite(value) && value >= 0.0 && value <= 100.0) {
            *out_usage = value;
            found = true;
        }
    }
    CFRelease(prop);
    return found;
}

static io_service_t mm_find_best_gpu_service(void) {
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, IOServiceMatching("IOAccelerator"), &iter) != KERN_SUCCESS) {
        return 0;
    }

    io_service_t selected = 0;
    io_service_t candidate = 0;
    while ((candidate = IOIteratorNext(iter)) != 0) {
        double usage = 0.0;
        if (mm_read_gpu_usage(candidate, &usage)) {
            selected = candidate;
            break;
        }
        IOObjectRelease(candidate);
    }
    IOObjectRelease(iter);
    return selected;
}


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

static void mm_clear_soc_power(MMSystemMonitor *m) {
    m->snap.hasSoCPackagePower = false;
    m->snap.socPackagePowerW = 0.0;
    m->snap.hasSoCBreakdown = false;
    m->snap.hasCPUPower = m->snap.hasGPUPower = false;
    m->snap.hasANEPower = m->snap.hasDRAMPower = false;
    m->snap.cpuPowerW = m->snap.gpuPowerW = 0.0;
    m->snap.anePowerW = m->snap.dramPowerW = 0.0;
}

static bool mm_setup_ioreport(MMSystemMonitor *m);
static bool mm_ensure_ioreport(MMSystemMonitor *m, double now_uptime);
static void mm_teardown_ioreport(MMSystemMonitor *m);
static bool mm_setup_smc(MMSystemMonitor *m);
static bool mm_sensor_setup_complete(MMSystemMonitor *m);
static bool mm_smc_read_cached_value(MMSystemMonitor *m, const MMSMCTempKey *entry,
                                     double *out_value);
static void mm_clear_smart_snapshot(MMSystemMonitor *m);
static double mm_read_hid_temp(MMSystemMonitor *m, CFTypeRef service);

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

static void mm_teardown_hid_temp_client(MMSystemMonitor *m) {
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
static bool mm_sensor_setup_complete(MMSystemMonitor *m) {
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
static bool mm_enumerate_hid_temp(MMSystemMonitor *m) {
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

// MARK: - Optional On-Demand Process Hash Table

static inline size_t mm_pid_hash(pid_t pid, size_t mask) {
    uint32_t x = (uint32_t)pid;
    x = ((x >> 16) ^ x) * 0x45d9f3bu;
    x = ((x >> 16) ^ x) * 0x45d9f3bu;
    x = (x >> 16) ^ x;
    return (size_t)x & mask;
}

static bool mm_proc_table_ensure(MMSystemMonitor *m) {
    if (m->proc_table) return true;
    m->proc_table = (MMProcEntry *)calloc(2048, sizeof(MMProcEntry));
    if (!m->proc_table) return false;
    m->proc_table_cap = 2048;
    m->proc_table_used = 0;
    m->proc_gen = 1;
    return true;
}

static void mm_proc_table_rehash(MMSystemMonitor *m, size_t new_cap) {
    MMProcEntry *nt = (MMProcEntry *)calloc(new_cap, sizeof(MMProcEntry));
    if (!nt) return;
    size_t mask = new_cap - 1;
    uint32_t keep_a = m->proc_gen;
    uint32_t keep_b = m->proc_gen > 0 ? m->proc_gen - 1 : 0;
    size_t used = 0;

    for (size_t i = 0; i < m->proc_table_cap; i++) {
        MMProcEntry *e = &m->proc_table[i];
        if (e->pid > 0 && (e->gen == keep_a || e->gen == keep_b)) {
            size_t slot = mm_pid_hash(e->pid, mask);
            while (nt[slot].pid != 0) slot = (slot + 1) & mask;
            nt[slot] = *e;
            used++;
        }
    }
    free(m->proc_table);
    m->proc_table = nt;
    m->proc_table_cap = new_cap;
    m->proc_table_used = used;
}

static MMProcEntry *mm_proc_table_upsert(MMSystemMonitor *m, pid_t pid, uint32_t curr_gen, uint32_t prev_gen, bool *out_found_prev) {
    *out_found_prev = false;
    if (!mm_proc_table_ensure(m)) return NULL;

    if (m->proc_table_used * 10 >= m->proc_table_cap * 6) {
        size_t live = 0;
        for (size_t i = 0; i < m->proc_table_cap; i++) {
            const MMProcEntry *e = &m->proc_table[i];
            if (e->pid > 0 && (e->gen == curr_gen || e->gen == prev_gen)) live++;
        }
        size_t target_cap = (live * 10 >= m->proc_table_cap * 6)
            ? (m->proc_table_cap * 2)
            : m->proc_table_cap;
        mm_proc_table_rehash(m, target_cap);
    }

    size_t mask = m->proc_table_cap - 1;
    size_t slot = mm_pid_hash(pid, mask);
    MMProcEntry *reusable = NULL;

    for (size_t probe = 0; probe < m->proc_table_cap; probe++) {
        MMProcEntry *e = &m->proc_table[slot];
        if (e->pid == 0) {
            MMProcEntry *dst = reusable ? reusable : e;
            if (!reusable) m->proc_table_used++;
            dst->pid = pid;
            return dst;
        }
        if (e->pid == pid) {
            if (e->gen == prev_gen) *out_found_prev = true;
            return e;
        }
        if (!reusable && e->gen != curr_gen && e->gen != prev_gen) reusable = e;
        slot = (slot + 1) & mask;
    }
    if (reusable) {
        reusable->pid = pid;
        return reusable;
    }
    return NULL;
}

// MARK: - Lifecycle

static bool mm_read_disk_driver_samples(MMDiskDriverSample *samples,
                                        int *out_count);

MMSystemMonitor *mm_monitor_create(void) {
    MMSystemMonitor *m = (MMSystemMonitor *)calloc(1, sizeof(MMSystemMonitor));
    if (!m) return NULL;

    m->host_port = mach_host_self();
    m->is_root = (geteuid() == 0);
    m->current_uid = (uint32_t)getuid();

    int ncpu = 1;
    size_t ncpu_sz = sizeof(ncpu);
    if (sysctlbyname("hw.logicalcpu", &ncpu, &ncpu_sz, NULL, 0) != 0 || ncpu < 1) {
        ncpu = (int)sysconf(_SC_NPROCESSORS_ONLN);
        if (ncpu < 1) ncpu = 1;
    }
    m->snap.coreCount = ncpu;
    m->snap.memoryPressure = MMMemoryPressureUnknown;
    strncpy(m->snap.netInterface, "-", sizeof(m->snap.netInterface) - 1);
    strncpy(m->snap.netIPAddress, "-", sizeof(m->snap.netIPAddress) - 1);
    m->snap.wifiInterface[0] = '\0';
    strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
    m->snap.diskName[0] = '\0';
    m->snap.networkUnavailableReason = MM_NETWORK_REASON_BASELINE;
    m->snap.smartUnavailableReason = MM_SMART_REASON_NOT_CHECKED;

    vm_size_t ps = 0;
    m->vm_page_size_known =
        host_page_size(m->host_port, &ps) == KERN_SUCCESS && ps > 0;
    m->vm_page_size = m->vm_page_size_known ? (double)ps : 0.0;

    uint64_t memsize = 0;
    size_t mem_sz = sizeof(memsize);
    if (sysctlbyname("hw.memsize", &memsize, &mem_sz, NULL, 0) == 0) {
        m->physical_memory_bytes = memsize;
    }

    m->last_cpu_uptime = -1000.0;
    m->last_disk_uptime = -1000.0;
    m->last_smart_uptime = -1000.0;
    m->last_ip_uptime = -1000.0;
    m->last_power_uptime = -1000.0;
    m->last_temp_uptime = -1000.0;
    m->last_sensor_setup_uptime = -1000.0;
    m->last_fan_setup_uptime = -1000.0;
    m->last_gpu_retry_uptime = mm_uptime_seconds();
    mm_setup_retry_state_init(&m->sensor_setup_retry);
    mm_setup_retry_state_init(&m->ioreport_setup_retry);
    mm_setup_retry_state_init(&m->smc_reopen_retry);
    mm_setup_retry_state_init(&m->fan_setup_retry);
    mm_setup_retry_state_init(&m->gpu_retry);
    m->current_thermal_state = -1;
    mm_network_state_init(&m->network_state);
    mm_interface_type_cache_init(&m->interface_type_cache);
    mm_clear_temp_readings(m);

    // gpuAvailable is set by mm_update_gpu once utilization is read.
    m->gpu_service = mm_find_best_gpu_service();

    // Initial setup attempts are recorded in the retry state: a
    // transient failure at login recovers with bounded backoff instead
    // of disabling the subsystem until relaunch.
    double setup_now = mm_uptime_seconds();
    mm_enumerate_hid_temp(m);
    mm_setup_smc(m);
    m->last_sensor_setup_uptime = setup_now;
    if (!mm_sensor_setup_complete(m)) {
        mm_setup_retry_record_failure(&m->sensor_setup_retry, setup_now);
    }
    mm_ensure_ioreport(m, setup_now);
    // Capture per-driver session baselines at launch so session totals are
    // since launch for drives present now, even if the Disk page is first
    // opened much later. Rate continuity starts invalidated: the first
    // Disk detail sample is a baseline (N/A), not an average since launch.
    m->snap.smartUnavailableReason = MM_SMART_REASON_NOT_CHECKED;
    m->snap.diskIOUnavailableReason = MM_DISK_IO_REASON_ENUMERATION_FAILED;
    mm_disk_io_state_init(&m->disk_io_state);
    MMDiskDriverSample disk_samples[MM_MAX_DISK_DRIVERS];
    int disk_sample_count = 0;
    if (mm_read_disk_driver_samples(disk_samples, &disk_sample_count)) {
        MMDiskIOResult disk_result;
        if (mm_disk_io_state_update(&m->disk_io_state, disk_samples,
                                    disk_sample_count, mm_uptime_seconds(),
                                    &disk_result)) {
            m->snap.diskIOAvailable = true;
            m->snap.diskIORateAvailable = false;
            m->snap.diskIOUnavailableReason = MM_DISK_IO_REASON_BASELINE;
            m->snap.diskSessionReadBytes = disk_result.session_read_bytes;
            m->snap.diskSessionWriteBytes = disk_result.session_write_bytes;
        }
    }
    mm_disk_io_state_invalidate_rate(&m->disk_io_state);
    mm_power_history_state_init(&m->power_history_state);
    m->snap.powerHistorySource = MM_POWER_SOURCE_NONE;
    return m;
}

void mm_monitor_destroy(MMSystemMonitor *m) {
    if (!m) return;
    if (m->prev_cpu_info) {
        vm_size_t sz = (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t);
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info, sz);
    }
    if (m->gpu_service != 0) IOObjectRelease(m->gpu_service);
    if (m->smc_conn != 0) IOServiceClose(m->smc_conn);
    if (m->host_port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self_, m->host_port);
    mm_teardown_hid_temp_client(m);
    if (m->hid_lib) dlclose(m->hid_lib);
    mm_teardown_ioreport(m);
    if (m->ioreport_lib) dlclose(m->ioreport_lib);
    free(m->net_sysctl_buf);
    free(m->proc_table);
    free(m->pids_buf);
    free(m);
}

void mm_monitor_reset_histories(MMSystemMonitor *m) {
    if (!m) return;
    m->snap.cpuHistoryCount = 0;
    m->snap.gpuHistoryCount = 0;
    m->snap.memHistoryCount = 0;
    m->snap.netHistoryCount = 0;
    m->snap.powerHistoryCount = 0;
    m->snap.powerHistorySource = MM_POWER_SOURCE_NONE;
    for (int i = 0; i < MM_HISTORY_LEN; i++) {
        m->snap.powerHistoryThermalStates[i] = -1;
    }
    mm_power_history_state_reset(&m->power_history_state);
    m->snap.diskIOHistoryCount = 0;
}

bool mm_monitor_needs_net_warmup(const MMSystemMonitor *m) {
    if (!m) return false;
    double now = mm_uptime_seconds();
    return !m->network_state.has_rate_baseline ||
           m->last_net_uptime <= 0.0 || (now - m->last_net_uptime) > 6.0;
}

void mm_monitor_handle_wake(MMSystemMonitor *m) {
    if (!m) return;
    // IOAccelerator services can be recreated across sleep/wake. Drop the
    // cached service so the first post-wake sample discovers a live one.
    if (m->gpu_service != 0) {
        IOObjectRelease(m->gpu_service);
        m->gpu_service = 0;
    }
    m->last_gpu_retry_uptime = 0.0;
    mm_setup_retry_force_due(&m->gpu_retry);
    m->snap.gpuAvailable = false;
    m->snap.gpuUsage = 0.0;
    // CPU tick baseline must not mix pre/post-sleep intervals.
    if (m->prev_cpu_info) {
        vm_size_t sz = (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t);
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info, sz);
        m->prev_cpu_info = NULL;
        m->prev_cpu_info_count = 0;
    }
    m->snap.cpuAvailable = false;
    m->last_cpu_uptime = -1000.0;
    // Network session segments survive sleep; rate continuity and
    // identity/IP/link state do not. The first post-wake sample is a
    // new baseline (rate N/A + chart gap), never a fake 0 B/s, and
    // bytes transferred while asleep are not silently dropped from
    // the session segment accounting.
    mm_network_state_invalidate_rate(&m->network_state);
    m->last_net_uptime = 0.0;
    m->snap.networkAvailable = false;
    m->snap.networkRateAvailable = false;
    m->snap.networkUnavailableReason = MM_NETWORK_REASON_BASELINE;
    m->snap.netInBps = m->snap.netOutBps = 0.0;
    m->snap.ethInBps = m->snap.ethOutBps = 0.0;
    m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
    m->snap.networkIPLookupAvailable = false;
    m->snap.networkHasIPv4 = false;
    m->snap.ethConnected = false;
    m->snap.ethLinkSpeedBps = 0.0;
    strncpy(m->snap.netInterface, "-", sizeof(m->snap.netInterface) - 1);
    strncpy(m->snap.netIPAddress, "-", sizeof(m->snap.netIPAddress) - 1);
    strncpy(m->snap.ethInterface, "-", sizeof(m->snap.ethInterface) - 1);
    strncpy(m->snap.ethIPAddress, "-", sizeof(m->snap.ethIPAddress) - 1);
    strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
    m->snap.wifiConnected = false;
    // SMART and root-volume state are pre-sleep until re-read; clear
    // them and reset the SMART throttle so the first Disk sample
    // after wake is fresh instead of up to 60 s stale.
    mm_clear_smart_snapshot(m);
    m->last_smart_uptime = -1000.0;
    m->last_disk_uptime = -1000.0;
    m->snap.diskAvailable = false;
    m->snap.diskName[0] = '\0';
    m->snap.diskFormat[0] = '\0';
    m->snap.diskVolumeInternalKnown = false;
    m->snap.diskVolumeIsInternal = false;
    m->snap.diskPurgeableAvailable = false;
    // Disk session baselines survive sleep; rate continuity does not.
    mm_disk_io_state_invalidate_rate(&m->disk_io_state);
    m->snap.diskIORateAvailable = false;
    m->snap.diskIOUnavailableReason = MM_DISK_IO_REASON_BASELINE;
    m->last_proc_mach_time = 0;
    m->last_proc_uptime = 0.0;
    m->snap.processCPURankingAvailable = false;
    m->snap.topCPUCount = 0;
    m->last_temp_uptime = -1000.0;
    // Sensors may be recreated across sleep/wake: drop stale readings and
    // smoothing, and re-enumerate on the first post-wake temperature update.
    // Retry backoff does not delay that first post-wake attempt.
    m->last_sensor_setup_uptime = -1000.0;
    mm_setup_retry_force_due(&m->sensor_setup_retry);
    mm_setup_retry_force_due(&m->fan_setup_retry);
    mm_setup_retry_force_due(&m->smc_reopen_retry);
    m->hid_wake_recovery_pending = true;
    m->snap.hasFan = false;
    m->snap.fanRPM = 0.0;
    m->fan_read_failures = 0;
    m->smc_power_failures = 0;
    mm_interface_type_cache_invalidate(&m->interface_type_cache);
    m->last_ip_uptime = -1000.0;
    mm_clear_temp_readings(m);
    mm_clear_temp_smoothers(m);
    m->last_power_uptime = -1000.0;
    mm_clear_soc_power(m);
    m->snap.hasSmcSystemPower = false;
    m->snap.smcSystemPowerW = 0.0;
    m->snap.hasAdapterPower = false;
    m->snap.adapterPowerW = 0.0;
    if (m->ioreport_prev_sample) {
        CFRelease(m->ioreport_prev_sample);
        m->ioreport_prev_sample = NULL;
    }
    m->ioreport_prev_uptime = 0.0;
    // The subscription itself is kept, but its first post-wake delta
    // must prove it is still live; a failed/implausible first delta
    // recreates it promptly instead of waiting out the failure count.
    mm_setup_retry_force_due(&m->ioreport_setup_retry);
    m->ioreport_wake_recovery_pending = true;
    m->ioreport_sample_failures = 0;
    m->proc_gen += 2;
    mm_monitor_reset_histories(m);
}

void mm_monitor_record_wifi(MMSystemMonitor *m,
                            bool power_on,
                            bool connected,
                            int rssi,
                            int noise,
                            double tx_rate_mbps,
                            const char *iface_name) {
    if (!m) return;
    m->snap.wifiPowerOn = power_on;
    m->snap.wifiConnected = connected;
    m->snap.wifiRSSI = rssi;
    m->snap.wifiNoise = noise;
    m->snap.wifiTxRateMbps = tx_rate_mbps;
    if (!iface_name || iface_name[0] == '\0') {
        m->snap.wifiInterface[0] = '\0';
        strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
        m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';
    } else {
        if (strcmp(m->snap.wifiInterface, iface_name) != 0) {
            strncpy(m->snap.wifiInterface, iface_name, sizeof(m->snap.wifiInterface) - 1);
            m->snap.wifiInterface[sizeof(m->snap.wifiInterface) - 1] = '\0';
            strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
            m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';
        }
    }
    if (!power_on || !connected) {
        strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
        m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';
    }
}

// MARK: - Samplers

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

static void mm_update_temperature(MMSystemMonitor *m) {
    double now = mm_uptime_seconds();

    // Re-enumerate with bounded backoff while a required-for-display
    // card is uncovered or unreadable, and periodically while healthy
    // (15 min), so a sensor list captured once at launch never locks
    // in a transient failure. A permanently missing optional fallback
    // (PMU2/NAND/representative) does not retry aggressively. Wake
    // forces the next attempt due immediately. Success is recorded
    // after the readings below, because cached counts alone do not
    // prove the services still answer.
    bool incomplete = !mm_sensor_setup_complete(m) ||
                      !mm_sensor_readings_complete(m);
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

static bool mm_smc_read_key(io_connect_t conn, const char key_str[4], MMSMCKeyData *out_data) {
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

static bool mm_smc_read_float(io_connect_t conn, const char key_str[4], double *out_val) {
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

static void mm_close_smc(MMSystemMonitor *m) {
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
static bool mm_setup_smc(MMSystemMonitor *m) {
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

static void mm_update_fan(MMSystemMonitor *m) {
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

// MARK: - IOReport SoC power (desktop)

// Release the subscription, its channel dictionary, and the baseline
// sample exactly once, and clear the SoC snapshot so a recreated
// subscription never presents the old subscription's last value. The
// dlopen handle and resolved symbols are kept for the retry attempt;
// destroy releases the handle last. Ownership of the subscription and
// sample objects follows the private API's Create naming, as before.
static void mm_teardown_ioreport(MMSystemMonitor *m) {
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
    m->ioreport_prev_sample = m->ioreport_create_samples(subscription, subbed, NULL);
    m->ioreport_prev_uptime = mm_uptime_seconds();
    return mm_ioreport_setup_complete(m);
}

// Ensure a usable subscription exists, retrying failed/incomplete
// setup with bounded backoff. Returns true when a subscription exists
// (possibly Energy-Model-only while CLPC recreation is pending).
static bool mm_ensure_ioreport(MMSystemMonitor *m, double now_uptime) {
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

    CFDictionaryRef sample =
        m->ioreport_create_samples(m->ioreport_subscription,
                                   m->ioreport_subbed_channels, NULL);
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
    if (elapsed < 0.5 || elapsed > 60.0) {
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
        bool breakdown;
        bool package_only;
    } MMSourceChoice;
    MMSourceChoice choice = {NULL, NULL, false, false};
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
            choice.breakdown = true;
        }
    }
    if (!choice.joules && mm_ioreport_package_available(clpc_saw)) {
        double package_w = clpc_j[6] / elapsed;
        if (isfinite(package_w) && package_w > 0.01 && package_w <= 80.0) {
            choice.joules = clpc_j;
            choice.saw = clpc_saw;
            choice.package_only = true;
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
    m->snap.hasSoCBreakdown = choice.breakdown;
    // Per-component availability: CPU/DRAM exactly zero is the frozen
    // signature, not a reading; GPU/ANE may legitimately sit at zero.
    m->snap.hasCPUPower = src_saw[1] && cpu_w > 0.01 && cpu_w <= 65.0;
    m->snap.hasGPUPower = (src_saw[2] || src_saw[5]) &&
                          gpu_w >= 0.0 && gpu_w <= 65.0;
    m->snap.hasANEPower = src_saw[3] && ane_w >= 0.0 && ane_w <= 65.0;
    m->snap.hasDRAMPower = src_saw[4] && dram_w > 0.01 && dram_w <= 65.0;
    if (choice.breakdown) {
        m->snap.hasCPUPower = m->snap.hasGPUPower = true;
        m->snap.hasANEPower = m->snap.hasDRAMPower = true;
    }
    m->snap.cpuPowerW = m->snap.hasCPUPower ? cpu_w : 0.0;
    m->snap.gpuPowerW = m->snap.hasGPUPower ? gpu_w : 0.0;
    m->snap.anePowerW = m->snap.hasANEPower ? ane_w : 0.0;
    m->snap.dramPowerW = m->snap.hasDRAMPower ? dram_w : 0.0;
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

static void mm_update_power(MMSystemMonitor *m) {
    double now = mm_uptime_seconds();
    // Retry a failed/incomplete IOReport setup with bounded backoff
    // before sampling. A just-created subscription only primes its
    // baseline here; SoC stays unavailable until the next update's
    // valid delta, and power history sees that honest gap (or the SMC
    // value) rather than a fabricated recovery point.
    mm_ensure_ioreport(m, now);
    mm_update_ioreport_power(m);

    if (m->smc_conn == 0) {
        // Sensor setup also retries opening SMC; power updates do not
        // spin on it. System/Adapter are unavailable, never stale.
        mm_read_smc_power(m);
        m->smc_power_failures = 0;
    } else if (mm_read_smc_power(m)) {
        m->smc_power_failures = 0;
        mm_setup_retry_record_success(&m->smc_reopen_retry);
    } else {
        m->smc_power_failures++;
        // Both power keys failing can mean absent keys or a stale
        // connection. Only reopen when the fundamental #KEY probe
        // also fails, and only with bounded backoff, so a machine
        // without PSTR/PDTR does not churn its SMC connection.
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
                bool reopened = mm_setup_smc(m);
                bool power_any = mm_read_smc_power(m);
                if (reopened || power_any) {
                    mm_setup_retry_record_success(&m->smc_reopen_retry);
                } else {
                    // Connection opened but still cannot enumerate or
                    // read power: back off instead of reopening every
                    // third power update.
                    mm_setup_retry_record_failure(&m->smc_reopen_retry, now);
                }
                m->smc_power_failures = 0;
            }
        }
    }
    mm_log_availability(&m->logged_power_ok, m->snap.hasSoCPackagePower || m->snap.hasSmcSystemPower, "Power");
}

// MARK: - GPU

static void mm_update_gpu(MMSystemMonitor *m, bool push_history) {
    bool found = false;
    double usage = 0.0;

    if (m->gpu_service != 0) {
        found = mm_read_gpu_usage(m->gpu_service, &usage);
        if (!found) {
            // The cached accelerator may have disappeared or stopped publishing stats.
            IOObjectRelease(m->gpu_service);
            m->gpu_service = 0;
        }
    }

    double now = mm_uptime_seconds();
    if (!found && m->gpu_service == 0 &&
        mm_setup_retry_due(&m->gpu_retry, now)) {
        m->last_gpu_retry_uptime = now;
        m->gpu_service = mm_find_best_gpu_service();
        if (m->gpu_service != 0) {
            found = mm_read_gpu_usage(m->gpu_service, &usage);
            if (!found) {
                IOObjectRelease(m->gpu_service);
                m->gpu_service = 0;
            }
        }
        if (!found) {
            mm_setup_retry_record_failure(&m->gpu_retry, now);
        }
    }
    if (found) mm_setup_retry_record_success(&m->gpu_retry);

    if (found) m->snap.gpuUsage = usage;
    m->snap.gpuAvailable = found;
    mm_log_availability(&m->logged_gpu_ok, found, "GPU utilization");
    if (!found) m->snap.gpuUsage = 0.0;
    // Preserve the 2s timeline: NaN marks an unavailable sample, not 0% GPU use.
    // SparklineView renders these sentinels as gaps in the history line.
    if (push_history) {
        mm_history_push(m->snap.gpuHistory, &m->snap.gpuHistoryCount,
                        found ? m->snap.gpuUsage : NAN);
    }
}

// MARK: - CPU

static void mm_update_cpu(MMSystemMonitor *m, bool push_history, double now_uptime) {
    // History points must be measured over their own interval: a
    // too-short call pushes a gap instead of duplicating the previous
    // value, and a long gap (sleep, stall) rebases instead of mixing
    // intervals. The baseline is only advanced by a real sample below.
    if (m->prev_cpu_info) {
        double elapsed = now_uptime - m->last_cpu_uptime;
        if (elapsed < 0.4) {
            if (push_history) {
                mm_history_push(m->snap.cpuHistory,
                                &m->snap.cpuHistoryCount, NAN);
            }
            return;
        }
        if (elapsed > 15.0) {
            vm_size_t sz = (vm_size_t)m->prev_cpu_info_count *
                           sizeof(integer_t);
            vm_deallocate(mach_task_self_,
                          (vm_address_t)m->prev_cpu_info, sz);
            m->prev_cpu_info = NULL;
            m->prev_cpu_info_count = 0;
        }
    }

    natural_t num_cpus = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t num_info = 0;

    if (host_processor_info(m->host_port, PROCESSOR_CPU_LOAD_INFO, &num_cpus, &info, &num_info) != KERN_SUCCESS || !info) {
        m->snap.cpuAvailable = false;
        if (push_history) {
            mm_history_push(m->snap.cpuHistory, &m->snap.cpuHistoryCount, NAN);
        }
        return;
    }
    m->last_cpu_uptime = now_uptime;

    double total_user = 0.0, total_sys = 0.0, total_all = 0.0;
    if (m->prev_cpu_info) {
        int curr_max = (int)(num_info / CPU_STATE_MAX);
        int prev_max = (int)(m->prev_cpu_info_count / CPU_STATE_MAX);
        int safe_count = (int)num_cpus;
        if (curr_max < safe_count) safe_count = curr_max;
        if (prev_max < safe_count) safe_count = prev_max;

        for (int i = 0; i < safe_count; i++) {
            int off = CPU_STATE_MAX * i;
            double user = (double)((uint32_t)info[off + CPU_STATE_USER]   - (uint32_t)m->prev_cpu_info[off + CPU_STATE_USER]);
            double sys  = (double)((uint32_t)info[off + CPU_STATE_SYSTEM] - (uint32_t)m->prev_cpu_info[off + CPU_STATE_SYSTEM]);
            double nice = (double)((uint32_t)info[off + CPU_STATE_NICE]   - (uint32_t)m->prev_cpu_info[off + CPU_STATE_NICE]);
            double idle = (double)((uint32_t)info[off + CPU_STATE_IDLE]   - (uint32_t)m->prev_cpu_info[off + CPU_STATE_IDLE]);
            total_user += user + nice;
            total_sys  += sys;
            total_all  += user + sys + nice + idle;
        }
        vm_size_t prev_sz = (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t);
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info, prev_sz);
    }

    m->prev_cpu_info = info;
    m->prev_cpu_info_count = num_info;

    m->snap.cpuAvailable = (total_all > 0.0);
    m->snap.cpuUsage = m->snap.cpuAvailable
        ? mm_clamp(((total_user + total_sys) / total_all) * 100.0, 0.0, 100.0)
        : 0.0;
    if (push_history) {
        mm_history_push(m->snap.cpuHistory, &m->snap.cpuHistoryCount,
                        m->snap.cpuAvailable ? m->snap.cpuUsage : NAN);
    }
}

// MARK: - Memory

static void mm_update_memory(MMSystemMonitor *m, bool push_history) {
    vm_statistics64_data_t stats;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (!m->vm_page_size_known) {
        vm_size_t ps = 0;
        m->vm_page_size_known =
            host_page_size(m->host_port, &ps) == KERN_SUCCESS && ps > 0;
        m->vm_page_size = m->vm_page_size_known ? (double)ps : 0.0;
    }
    if (m->physical_memory_bytes == 0) {
        uint64_t memsize = 0;
        size_t mem_sz = sizeof(memsize);
        if (sysctlbyname("hw.memsize", &memsize, &mem_sz, NULL, 0) == 0) {
            m->physical_memory_bytes = memsize;
        }
    }
    if (!m->vm_page_size_known ||
        host_statistics64(m->host_port, HOST_VM_INFO64, (host_info64_t)&stats, &count) != KERN_SUCCESS) {
        m->snap.memoryAvailable = false;
        m->snap.memoryPressure = MMMemoryPressureUnknown;
        m->snap.swapAvailable = false;
        if (push_history) {
            mm_history_push(m->snap.memHistory, &m->snap.memHistoryCount, NAN);
        }
        return;
    }

    uint64_t app_pages = (stats.internal_page_count >= stats.purgeable_count)
        ? (stats.internal_page_count - stats.purgeable_count) : 0;
    double total_bytes = (double)m->physical_memory_bytes;
    double used_bytes = ((double)app_pages + (double)stats.wire_count + (double)stats.compressor_page_count) * m->vm_page_size;
    // Components that cannot reconcile with physical memory are not a
    // reading: report unavailable instead of clamping to a fake total.
    bool reconciles = total_bytes > 0.0 && used_bytes <= total_bytes * 1.05;
    if (!reconciles) {
        m->snap.memoryAvailable = false;
        m->snap.memoryPressure = MMMemoryPressureUnknown;
        m->snap.swapAvailable = false;
        if (push_history) {
            mm_history_push(m->snap.memHistory, &m->snap.memHistoryCount, NAN);
        }
        return;
    }
    if (used_bytes > total_bytes) used_bytes = total_bytes;

    const double gb = 1073741824.0;
    m->snap.memoryAvailable = (total_bytes > 0.0);
    m->snap.memoryTotalGB = total_bytes / gb;
    m->snap.memoryUsedGB  = used_bytes / gb;
    m->snap.memoryPercent = (total_bytes > 0.0) ? mm_clamp((used_bytes / total_bytes) * 100.0, 0.0, 100.0) : 0.0;
    m->snap.memAppGB        = (double)app_pages * m->vm_page_size / gb;
    m->snap.memWiredGB      = (double)stats.wire_count * m->vm_page_size / gb;
    m->snap.memCompressedGB = (double)stats.compressor_page_count * m->vm_page_size / gb;
    m->snap.memCachedGB     = (double)(stats.external_page_count + stats.purgeable_count) * m->vm_page_size / gb;

    struct xsw_usage swap;
    size_t swap_sz = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &swap_sz, NULL, 0) == 0) {
        m->snap.swapAvailable = true;
        m->snap.swapUsedGB  = (double)swap.xsu_used / gb;
        m->snap.swapTotalGB = (double)swap.xsu_total / gb;
    } else {
        m->snap.swapAvailable = false;
    }

    int32_t pressure_raw = 0;
    size_t pressure_sz = sizeof(pressure_raw);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure_raw, &pressure_sz, NULL, 0) == 0 &&
        pressure_sz == sizeof(pressure_raw)) {
        m->snap.memoryPressure = mm_memory_pressure_from_raw(pressure_raw);
    } else {
        m->snap.memoryPressure = MMMemoryPressureUnknown;
    }

    if (push_history) {
        mm_history_push(m->snap.memHistory, &m->snap.memHistoryCount,
                        m->snap.memoryAvailable ? m->snap.memoryPercent : NAN);
    }
}

// MARK: - Disk, live I/O & NVMe SMART

static void mm_update_disk(MMSystemMonitor *m) {
    m->snap.diskAvailable = false;
    m->snap.diskName[0] = '\0';
    m->snap.diskPurgeableAvailable = false;
    m->snap.diskPurgeableGB = 0.0;
    // Badges come from the root volume itself, never hardcoded: unknown
    // format/location stays empty/not-known and the UI omits the badge.
    m->snap.diskFormat[0] = '\0';
    m->snap.diskVolumeInternalKnown = false;
    m->snap.diskVolumeIsInternal = false;
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, CFSTR("/"), kCFURLPOSIXPathStyle, true);
    if (!url) return;

    CFTypeRef name_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeNameKey, &name_ref, NULL) && name_ref) {
        mm_copy_cfstring(name_ref, m->snap.diskName, sizeof(m->snap.diskName));
        CFRelease(name_ref);
    }
    CFTypeRef format_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeLocalizedFormatDescriptionKey,
                                        &format_ref, NULL) && format_ref) {
        mm_copy_cfstring(format_ref, m->snap.diskFormat,
                         sizeof(m->snap.diskFormat));
        CFRelease(format_ref);
    }
    CFTypeRef internal_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeIsInternalKey,
                                        &internal_ref, NULL) && internal_ref) {
        if (CFGetTypeID(internal_ref) == CFBooleanGetTypeID()) {
            m->snap.diskVolumeInternalKnown = true;
            m->snap.diskVolumeIsInternal =
                CFBooleanGetValue((CFBooleanRef)internal_ref);
        }
        CFRelease(internal_ref);
    }

    CFTypeRef total_ref = NULL, imp_ref = NULL, reg_ref = NULL;
    int64_t total_val = 0, imp_val = 0, reg_val = 0;
    bool ok_total = false, ok_imp = false, ok_reg = false;

    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeTotalCapacityKey, &total_ref, NULL) && total_ref) {
        ok_total = mm_cfnumber_to_int64(total_ref, &total_val);
        CFRelease(total_ref);
    }
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityForImportantUsageKey, &imp_ref, NULL) && imp_ref) {
        ok_imp = mm_cfnumber_to_int64(imp_ref, &imp_val);
        CFRelease(imp_ref);
    }
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityKey, &reg_ref, NULL) && reg_ref) {
        ok_reg = mm_cfnumber_to_int64(reg_ref, &reg_val);
        CFRelease(reg_ref);
    }
    CFRelease(url);

    bool ok_avail = ok_imp || ok_reg;
    int64_t avail_val = ok_imp ? imp_val : reg_val;
    if (!ok_total || !ok_avail || total_val <= 0 || avail_val < 0 ||
        avail_val > total_val) {
        return;
    }

    int64_t used_val = total_val - avail_val;

    m->snap.diskTotalGB = (double)total_val / 1e9;
    m->snap.diskUsedGB  = (double)used_val / 1e9;
    m->snap.diskFreeGB  = m->snap.diskTotalGB - m->snap.diskUsedGB;
    if (m->snap.diskFreeGB < 0.0) m->snap.diskFreeGB = 0.0;
    // Purgeable is only the proven difference of the two capacity
    // readings; with one reading missing (or inconsistent) it is
    // unavailable, never a guessed zero.
    m->snap.diskPurgeableAvailable = ok_imp && ok_reg && imp_val >= reg_val;
    m->snap.diskPurgeableGB = m->snap.diskPurgeableAvailable
        ? (double)(imp_val - reg_val) / 1e9 : 0.0;
    m->snap.diskPercent = mm_clamp((m->snap.diskUsedGB / m->snap.diskTotalGB) * 100.0, 0.0, 100.0);
    m->snap.diskAvailable = true;
}

static bool mm_is_virtual_disk_driver(io_registry_entry_t entry) {
    // Skip mounted disk images (DMG) and virtual block devices so I/O reflects
    // physical drives (internal NVMe + external USB/Thunderbolt).
    io_registry_entry_t parent = 0;
    if (IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS && parent != 0) {
        bool is_img = IOObjectConformsTo(parent, "AppleDiskImageDevice") ||
                      IOObjectConformsTo(parent, "IOHDIXHDDrive");
        IOObjectRelease(parent);
        if (is_img) return true;
    }
    CFTypeRef proto = IORegistryEntrySearchCFProperty(
        entry, kIOServicePlane, CFSTR(kIOPropertyProtocolCharacteristicsKey),
        kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
    if (proto) {
        bool is_virtual = false;
        if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
            CFTypeRef interconnect = CFDictionaryGetValue(
                (CFDictionaryRef)proto,
                CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
            is_virtual = mm_cfstring_equals(
                interconnect, CFSTR(kIOPropertyPhysicalInterconnectTypeVirtual));
        }
        CFRelease(proto);
        if (is_virtual) return true;
    }
    return false;
}

// Enumerate physical non-virtual IOBlockStorageDrivers with per-driver
// identity (registry entry ID) and both byte counters. Any physical driver
// that cannot be identified or read completely fails the whole sample:
// reporting a partial sum as "all physical drives" would be a fabrication.
// Zero counters are valid readings.
static bool mm_read_disk_driver_samples(MMDiskDriverSample *samples,
                                        int *out_count) {
    if (!samples || !out_count) return false;
    *out_count = 0;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, IOServiceMatching("IOBlockStorageDriver"), &iter) != KERN_SUCCESS) {
        return false;
    }
    bool ok = true;
    int count = 0;
    io_registry_entry_t entry = 0;
    while ((entry = IOIteratorNext(iter)) != 0) {
        if (ok && !mm_is_virtual_disk_driver(entry)) {
            uint64_t registry_id = 0;
            int64_t read_bytes = 0, write_bytes = 0;
            bool readable =
                IORegistryEntryGetRegistryEntryID(entry, &registry_id) ==
                    KERN_SUCCESS &&
                registry_id != 0;
            CFTypeRef stats_ref = readable
                ? IORegistryEntryCreateCFProperty(
                      entry, CFSTR(kIOBlockStorageDriverStatisticsKey),
                      kCFAllocatorDefault, 0)
                : NULL;
            if (stats_ref && CFGetTypeID(stats_ref) == CFDictionaryGetTypeID()) {
                CFDictionaryRef dict = (CFDictionaryRef)stats_ref;
                readable =
                    mm_cfnumber_to_int64(
                        CFDictionaryGetValue(
                            dict,
                            CFSTR(kIOBlockStorageDriverStatisticsBytesReadKey)),
                        &read_bytes) &&
                    read_bytes >= 0 &&
                    mm_cfnumber_to_int64(
                        CFDictionaryGetValue(
                            dict,
                            CFSTR(kIOBlockStorageDriverStatisticsBytesWrittenKey)),
                        &write_bytes) &&
                    write_bytes >= 0;
            } else {
                readable = false;
            }
            if (stats_ref) CFRelease(stats_ref);
            if (!readable || count >= MM_MAX_DISK_DRIVERS) {
                ok = false;
            } else {
                samples[count].registry_id = registry_id;
                samples[count].read_bytes = (uint64_t)read_bytes;
                samples[count].write_bytes = (uint64_t)write_bytes;
                count++;
            }
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(iter);
    if (!ok || count == 0) return false;
    *out_count = count;
    return true;
}

static void mm_update_disk_io(MMSystemMonitor *m, double now_uptime) {
    MMDiskDriverSample samples[MM_MAX_DISK_DRIVERS];
    int sample_count = 0;
    MMDiskIOResult result;
    bool ok = mm_read_disk_driver_samples(samples, &sample_count) &&
              mm_disk_io_state_update(&m->disk_io_state, samples,
                                      sample_count, now_uptime, &result);
    if (!ok) {
        // Enumeration/state failure: unavailable + history gap. Per-driver
        // session state is retained for recovery; rate continuity is not,
        // so the next successful sample is a fresh baseline, not an
        // average across the failure.
        mm_disk_io_state_invalidate_rate(&m->disk_io_state);
        m->snap.diskIOAvailable = false;
        m->snap.diskIORateAvailable = false;
        m->snap.diskIOUnavailableReason =
            MM_DISK_IO_REASON_ENUMERATION_FAILED;
        m->snap.diskReadBps = m->snap.diskWriteBps = 0.0;
        int c_r = m->snap.diskIOHistoryCount;
        int c_w = m->snap.diskIOHistoryCount;
        mm_history_push(m->snap.diskReadHistory, &c_r, NAN);
        mm_history_push(m->snap.diskWriteHistory, &c_w, NAN);
        m->snap.diskIOHistoryCount = c_r;
        return;
    }
    m->snap.diskIOAvailable = true;
    m->snap.diskIORateAvailable = result.rate_available;
    m->snap.diskIOUnavailableReason = result.unavailable_reason;
    m->snap.diskReadBps = result.read_bps;
    m->snap.diskWriteBps = result.write_bps;
    m->snap.diskSessionReadBytes = result.session_read_bytes;
    m->snap.diskSessionWriteBytes = result.session_write_bytes;

    int c_r = m->snap.diskIOHistoryCount;
    int c_w = m->snap.diskIOHistoryCount;
    mm_history_push(m->snap.diskReadHistory, &c_r,
                    result.rate_available ? result.read_bps : NAN);
    mm_history_push(m->snap.diskWriteHistory, &c_w,
                    result.rate_available ? result.write_bps : NAN);
    m->snap.diskIOHistoryCount = c_r;
}

// SMART is bound to the internal SSD only. Candidates from every match
// source are filtered by Protocol Characteristics location (searched
// through registry parents, with the top-level location/interconnect
// properties AppleANS3NVMeController publishes as fallback), deduplicated
// by registry entry ID, and grouped by ancestor/descendant relationship
// so the block device and its controller count as one physical drive.
// An external Thunderbolt/USB NVMe can therefore never win by enumeration
// order. If several distinct internal drives remain, only a unique
// Apple Fabric (internal Apple SSD interconnect) group is accepted;
// anything else is unavailable rather than a guess.
#define MM_MAX_SMART_CANDIDATES 16

typedef struct {
    io_service_t service;
    uint64_t     registry_id;
    int          priority; // 0 SMART-capable, 1 block device, 2 controller
    bool         is_apple_fabric;
    char         model[64];
} MMSmartCandidate;

static CFTypeRef mm_search_registry_property(io_registry_entry_t entry,
                                             CFStringRef key) {
    return IORegistryEntrySearchCFProperty(
        entry, kIOServicePlane, key, kCFAllocatorDefault,
        kIORegistryIterateRecursively | kIORegistryIterateParents);
}

static void mm_smart_candidate_metadata(io_service_t svc, bool *out_internal,
                                        bool *out_apple_fabric,
                                        char model[64]) {
    *out_internal = false;
    *out_apple_fabric = false;
    model[0] = '\0';
    bool location_found = false;
    bool interconnect_found = false;

    CFTypeRef proto = mm_search_registry_property(
        svc, CFSTR(kIOPropertyProtocolCharacteristicsKey));
    if (proto) {
        if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = (CFDictionaryRef)proto;
            CFTypeRef location = CFDictionaryGetValue(
                dict, CFSTR(kIOPropertyPhysicalInterconnectLocationKey));
            if (location && CFGetTypeID(location) == CFStringGetTypeID()) {
                location_found = true;
                *out_internal = mm_cfstring_equals(
                    location, CFSTR(kIOPropertyInternalKey));
            }
            CFTypeRef interconnect = CFDictionaryGetValue(
                dict, CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
            if (interconnect &&
                CFGetTypeID(interconnect) == CFStringGetTypeID()) {
                interconnect_found = true;
                *out_apple_fabric =
                    mm_cfstring_equals(interconnect, CFSTR("Apple Fabric"));
            }
        }
        CFRelease(proto);
    }
    // AppleANS3NVMeController also publishes location/interconnect as
    // top-level properties. Only consult them when the protocol
    // dictionary said nothing, so a nearer External verdict stands.
    if (!location_found) {
        CFTypeRef location = mm_search_registry_property(
            svc, CFSTR(kIOPropertyPhysicalInterconnectLocationKey));
        if (location) {
            *out_internal =
                mm_cfstring_equals(location, CFSTR(kIOPropertyInternalKey));
            CFRelease(location);
        }
    }
    if (!interconnect_found) {
        CFTypeRef interconnect = mm_search_registry_property(
            svc, CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
        if (interconnect) {
            *out_apple_fabric =
                mm_cfstring_equals(interconnect, CFSTR("Apple Fabric"));
            CFRelease(interconnect);
        }
    }

    CFTypeRef device = mm_search_registry_property(
        svc, CFSTR(kIOPropertyDeviceCharacteristicsKey));
    if (device) {
        if (CFGetTypeID(device) == CFDictionaryGetTypeID()) {
            mm_copy_cfstring(
                CFDictionaryGetValue((CFDictionaryRef)device,
                                     CFSTR(kIOPropertyProductNameKey)),
                model, 64);
        }
        CFRelease(device);
    }
    if (model[0] == '\0') {
        // Controller-published model (e.g. "APPLE SSD AP0512Q"). The serial
        // number property beside it is deliberately never read.
        CFTypeRef model_ref =
            mm_search_registry_property(svc, CFSTR("Model Number"));
        if (model_ref) {
            mm_copy_cfstring(model_ref, model, 64);
            CFRelease(model_ref);
        }
    }
}

static bool mm_registry_entry_has_ancestor(io_registry_entry_t entry,
                                           uint64_t ancestor_id) {
    io_registry_entry_t current = entry;
    bool release_current = false;
    bool found = false;
    for (int depth = 0; depth < 64; depth++) {
        io_registry_entry_t parent = 0;
        if (IORegistryEntryGetParentEntry(current, kIOServicePlane,
                                          &parent) != KERN_SUCCESS ||
            parent == 0) {
            break;
        }
        if (release_current) IOObjectRelease(current);
        current = parent;
        release_current = true;
        uint64_t id = 0;
        if (IORegistryEntryGetRegistryEntryID(current, &id) == KERN_SUCCESS &&
            id == ancestor_id) {
            found = true;
            break;
        }
    }
    if (release_current) IOObjectRelease(current);
    return found;
}

// Collect internal candidates from one matching source. The matching
// dictionary is consumed. False means identity/overflow trouble: the
// caller must report unavailable instead of using a partial candidate set.
static bool mm_collect_smart_candidates(CFMutableDictionaryRef matching,
                                        int priority,
                                        MMSmartCandidate *candidates,
                                        int *count) {
    if (!matching) return false;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, matching, &iter) !=
        KERN_SUCCESS) {
        return false;
    }
    bool ok = true;
    io_service_t svc = 0;
    while ((svc = IOIteratorNext(iter)) != 0) {
        if (!ok) {
            IOObjectRelease(svc);
            continue;
        }
        bool is_internal = false;
        bool is_apple_fabric = false;
        char model[64];
        mm_smart_candidate_metadata(svc, &is_internal, &is_apple_fabric,
                                    model);
        if (!is_internal) {
            IOObjectRelease(svc);
            continue;
        }
        uint64_t registry_id = 0;
        if (IORegistryEntryGetRegistryEntryID(svc, &registry_id) !=
                KERN_SUCCESS ||
            registry_id == 0) {
            ok = false;
            IOObjectRelease(svc);
            continue;
        }
        MMSmartCandidate *existing = NULL;
        for (int i = 0; i < *count; i++) {
            if (candidates[i].registry_id == registry_id) {
                existing = &candidates[i];
                break;
            }
        }
        if (existing) {
            existing->is_apple_fabric =
                existing->is_apple_fabric || is_apple_fabric;
            if (existing->model[0] == '\0' && model[0] != '\0') {
                strncpy(existing->model, model, sizeof(existing->model) - 1);
            }
            IOObjectRelease(svc);
            continue;
        }
        if (*count >= MM_MAX_SMART_CANDIDATES) {
            ok = false;
            IOObjectRelease(svc);
            continue;
        }
        MMSmartCandidate *candidate = &candidates[(*count)++];
        candidate->service = svc; // ownership transferred
        candidate->registry_id = registry_id;
        candidate->priority = priority;
        candidate->is_apple_fabric = is_apple_fabric;
        strncpy(candidate->model, model, sizeof(candidate->model) - 1);
        candidate->model[sizeof(candidate->model) - 1] = '\0';
    }
    IOObjectRelease(iter);
    return ok;
}

static bool mm_read_nvme_smart_service(io_service_t svc,
                                       MMNVMeSMARTData *raw) {
    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(
        svc, MM_NVME_SMART_USER_CLIENT_TYPE_ID, kIOCFPlugInInterfaceID,
        &plug, &score);
    if (kr != KERN_SUCCESS || !plug) return false;
    bool ok = false;
    MMIONVMeSMARTInterface **smart_iface = NULL;
    HRESULT hr = (*plug)->QueryInterface(
        plug, CFUUIDGetUUIDBytes(MM_NVME_SMART_INTERFACE_ID),
        (LPVOID *)&smart_iface);
    if (hr == S_OK && smart_iface) {
        memset(raw, 0, sizeof(*raw));
        IOReturn sr = (*smart_iface)->SMARTReadData(smart_iface, raw);
        ok = (sr == kIOReturnSuccess);
        if (!ok) {
            os_log_info(mm_log(), "NVMe SMARTReadData failed: 0x%x", sr);
        }
        (*smart_iface)->Release(smart_iface);
    }
    IODestroyPlugInInterface(plug);
    return ok;
}

static void mm_clear_smart_snapshot(MMSystemMonitor *m) {
    m->snap.hasSmart = false;
    m->snap.smartUnavailableReason = MM_SMART_REASON_NOT_CHECKED;
    m->snap.smartStatusOK = false;
    m->snap.smartTempAvailable = false;
    m->snap.smartModel[0] = '\0';
    m->snap.smartCriticalWarning = 0;
    m->snap.smartTotalWrittenTB = 0.0;
    m->snap.smartTotalReadTB = 0.0;
    m->snap.smartTempC = 0;
    m->snap.smartPercentageUsed = 0;
    m->snap.smartWearRemainingPercent = 0;
    m->snap.smartAvailableSparePercent = 0;
    m->snap.smartAvailableSpareThresholdPercent = 0;
    m->snap.smartMediaErrors = 0;
    m->snap.smartPowerCycles = 0;
    m->snap.smartPowerOnHours = 0;
}

static bool mm_fill_smart_snapshot(MMSystemMonitor *m,
                                   const MMNVMeSMARTData *raw,
                                   const char *model) {
    bool any_counter_nonzero =
        raw->DATA_UNITS_READ[0] || raw->DATA_UNITS_READ[1] ||
        raw->DATA_UNITS_WRITTEN[0] || raw->DATA_UNITS_WRITTEN[1] ||
        raw->POWER_CYCLES[0] || raw->POWER_CYCLES[1] ||
        raw->POWER_ON_HOURS[0] || raw->POWER_ON_HOURS[1] ||
        raw->MEDIA_ERRORS[0] || raw->MEDIA_ERRORS[1];
    if (!mm_smart_log_is_valid((int)raw->AVAILABLE_SPARE,
                               (int)raw->AVAILABLE_SPARE_THRESHOLD,
                               (int)raw->PERCENTAGE_USED,
                               (int)raw->TEMPERATURE,
                               any_counter_nonzero)) {
        return false;
    }
    m->snap.hasSmart = true;
    m->snap.smartUnavailableReason = MM_SMART_REASON_NONE;
    m->snap.smartCriticalWarning = (int)raw->CRITICAL_WARNING;
    m->snap.smartPercentageUsed = (int)raw->PERCENTAGE_USED;
    m->snap.smartWearRemainingPercent =
        mm_smart_wear_remaining_percent(m->snap.smartPercentageUsed);
    m->snap.smartAvailableSparePercent = (int)raw->AVAILABLE_SPARE;
    m->snap.smartAvailableSpareThresholdPercent =
        (int)raw->AVAILABLE_SPARE_THRESHOLD;
    m->snap.smartMediaErrors =
        mm_u128_saturate_u64(raw->MEDIA_ERRORS[0], raw->MEDIA_ERRORS[1]);
    m->snap.smartStatusOK = mm_smart_status_ok(
        m->snap.smartCriticalWarning, m->snap.smartAvailableSparePercent,
        m->snap.smartAvailableSpareThresholdPercent,
        m->snap.smartPercentageUsed, m->snap.smartMediaErrors);
    if (model && model[0] != '\0') {
        strncpy(m->snap.smartModel, model, sizeof(m->snap.smartModel) - 1);
        m->snap.smartModel[sizeof(m->snap.smartModel) - 1] = '\0';
    }
    m->snap.smartTotalReadTB =
        mm_nvme_data_units_to_tb(raw->DATA_UNITS_READ[0],
                                 raw->DATA_UNITS_READ[1]);
    m->snap.smartTotalWrittenTB =
        mm_nvme_data_units_to_tb(raw->DATA_UNITS_WRITTEN[0],
                                 raw->DATA_UNITS_WRITTEN[1]);
    int temp_k = (int)raw->TEMPERATURE;
    m->snap.smartTempAvailable = mm_smart_temperature_is_valid(temp_k);
    m->snap.smartTempC = m->snap.smartTempAvailable
        ? mm_nvme_kelvin_to_celsius(temp_k) : 0;
    m->snap.smartPowerCycles =
        mm_u128_saturate_u64(raw->POWER_CYCLES[0], raw->POWER_CYCLES[1]);
    m->snap.smartPowerOnHours =
        mm_u128_saturate_u64(raw->POWER_ON_HOURS[0], raw->POWER_ON_HOURS[1]);
    return true;
}

static void mm_update_disk_smart(MMSystemMonitor *m) {
    mm_clear_smart_snapshot(m);
    MMSmartCandidate candidates[MM_MAX_SMART_CANDIDATES];
    memset(candidates, 0, sizeof(candidates));
    int candidate_count = 0;
    bool ok = true;

    // Apple Silicon (M1-M4) exposes "NVMe SMART Capable" on
    // IONVMeBlockStorageDevice under AppleANS3NVMeController rather than
    // generic IONVMeController. All three sources are internal-filtered;
    // source order is only a read preference within one physical drive.
    CFMutableDictionaryRef prop_match = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef matching = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (prop_match && matching) {
        CFDictionarySetValue(prop_match, CFSTR("NVMe SMART Capable"),
                             kCFBooleanTrue);
        CFDictionarySetValue(matching, CFSTR(kIOPropertyMatchKey),
                             prop_match);
        CFRelease(prop_match);
        ok = mm_collect_smart_candidates(matching, 0, candidates,
                                         &candidate_count);
    } else {
        if (prop_match) CFRelease(prop_match);
        if (matching) CFRelease(matching);
        ok = false;
    }
    if (ok) {
        ok = mm_collect_smart_candidates(
            IOServiceMatching("IONVMeBlockStorageDevice"), 1, candidates,
            &candidate_count);
    }
    if (ok) {
        ok = mm_collect_smart_candidates(
            IOServiceMatching("AppleANS3NVMeController"), 2, candidates,
            &candidate_count);
    }

    bool got_smart = false;
    int smart_reason = !ok ? MM_SMART_REASON_SEARCH_FAILED
        : candidate_count == 0 ? MM_SMART_REASON_NO_INTERNAL_SSD
        : MM_SMART_REASON_READ_FAILED;
    if (ok && candidate_count > 0) {
        // Group candidates that are the same physical drive (ancestor /
        // descendant, e.g. controller + its block device).
        int group[MM_MAX_SMART_CANDIDATES];
        for (int i = 0; i < candidate_count; i++) group[i] = i;
        for (int i = 0; i < candidate_count; i++) {
            for (int j = i + 1; j < candidate_count; j++) {
                if (group[i] == group[j]) continue;
                bool related =
                    mm_registry_entry_has_ancestor(
                        candidates[i].service, candidates[j].registry_id) ||
                    mm_registry_entry_has_ancestor(
                        candidates[j].service, candidates[i].registry_id);
                if (!related) continue;
                int from = group[j];
                int to = group[i];
                for (int k = 0; k < candidate_count; k++) {
                    if (group[k] == from) group[k] = to;
                }
            }
        }
        int group_count = 0;
        int apple_fabric_groups = 0;
        int apple_fabric_group = -1;
        for (int i = 0; i < candidate_count; i++) {
            bool first_of_group = true;
            bool group_is_apple_fabric = false;
            for (int j = 0; j < candidate_count; j++) {
                if (group[j] != group[i]) continue;
                if (j < i) first_of_group = false;
                if (candidates[j].is_apple_fabric) {
                    group_is_apple_fabric = true;
                }
            }
            if (!first_of_group) continue;
            group_count++;
            if (group_is_apple_fabric) {
                apple_fabric_groups++;
                apple_fabric_group = group[i];
            }
        }
        int selected_group = -1;
        if (group_count == 1) {
            selected_group = group[0];
        } else if (apple_fabric_groups == 1) {
            selected_group = apple_fabric_group;
        } else {
            smart_reason = MM_SMART_REASON_AMBIGUOUS_INTERNAL;
        }
        if (selected_group >= 0) {
            const char *group_model = "";
            for (int i = 0; i < candidate_count; i++) {
                if (group[i] == selected_group &&
                    candidates[i].model[0] != '\0') {
                    group_model = candidates[i].model;
                    break;
                }
            }
            // Candidates were collected in source-priority order; trying
            // each service of the same physical drive is safe, trying a
            // different drive would not be.
            for (int i = 0; i < candidate_count && !got_smart; i++) {
                if (group[i] != selected_group) continue;
                MMNVMeSMARTData raw;
                if (mm_read_nvme_smart_service(candidates[i].service,
                                               &raw)) {
                    const char *model = candidates[i].model[0] != '\0'
                        ? candidates[i].model : group_model;
                    if (mm_fill_smart_snapshot(m, &raw, model)) {
                        got_smart = true;
                    } else {
                        smart_reason = MM_SMART_REASON_INVALID_DATA;
                    }
                }
            }
        }
    }
    for (int i = 0; i < candidate_count; i++) {
        IOObjectRelease(candidates[i].service);
    }
    if (!got_smart) {
        mm_clear_smart_snapshot(m);
        m->snap.smartUnavailableReason = smart_reason;
        os_log_info(mm_log(), "NVMe SMART data unavailable");
    }
}

// MARK: - Network

// Interface classification from SCNetworkInterfaceGetInterfaceType, used
// internally to find the Ethernet interface; not part of the snapshot.
// The type enum and cache live in SystemMonitor.h/CoreHelpers.c so the
// TTL policy is unit-tested: authoritative Ethernet/Wi-Fi/cellular
// classifications are cached 5 minutes, fallback/Other only 15 s, and
// wake invalidates the cache. A USB/Thunderbolt Ethernet that appears
// before SystemConfiguration registers it therefore recovers promptly
// instead of staying Other until relaunch.

static MMNetIfaceEntry *mm_find_or_add_iface(MMSystemMonitor *m, uint16_t index,
                                             double now_uptime) {
    char name_buf[IFNAMSIZ] = {0};
    if (!if_indextoname((unsigned int)index, name_buf)) return NULL;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (e->index != index) continue;
        if (strcmp(e->name, name_buf) != 0) {
            // Index reused by a different interface: drop the old identity
            // and counter baseline instead of misclassifying forever.
            memset(e, 0, sizeof(*e));
            e->index = index;
            strncpy(e->name, name_buf, sizeof(e->name) - 1);
            e->is_physical = mm_is_physical_iface(e->name);
        }
        e->last_seen_uptime = now_uptime;
        return e;
    }
    if (m->net_iface_count >= MM_MAX_NET_IFACES) {
        // Evict the stalest entry not seen this tick so transient
        // interfaces (VPN/bridge churn) cannot lock out physical ones.
        int victim = -1;
        double oldest = now_uptime;
        for (int i = 0; i < m->net_iface_count; i++) {
            MMNetIfaceEntry *e = &m->net_ifaces[i];
            if (!e->seen_this_tick && e->last_seen_uptime < oldest) {
                oldest = e->last_seen_uptime;
                victim = i;
            }
        }
        if (victim < 0) return NULL;
        m->net_ifaces[victim] = m->net_ifaces[--m->net_iface_count];
    }
    MMNetIfaceEntry *e = &m->net_ifaces[m->net_iface_count++];
    memset(e, 0, sizeof(*e));
    e->index = index;
    strncpy(e->name, name_buf, sizeof(e->name) - 1);
    e->is_physical = mm_is_physical_iface(e->name);
    e->last_seen_uptime = now_uptime;
    return e;
}

// The interface carrying the default route, per configd. Empty when there
// is no default route.
static void mm_primary_interface_name(char *out, size_t out_len) {
    out[0] = '\0';
    // Created once and kept: this runs on the sampler queue only. A
    // failed creation is retried on the next call because store stays
    // NULL; a missing value simply means no default route is known.
    static SCDynamicStoreRef store = NULL;
    if (!store) store = SCDynamicStoreCreate(NULL, CFSTR("MiniMonitor"), NULL, NULL);
    if (!store) return;
    CFDictionaryRef global = (CFDictionaryRef)SCDynamicStoreCopyValue(
        store, CFSTR("State:/Network/Global/IPv4"));
    if (global) {
        if (CFGetTypeID(global) == CFDictionaryGetTypeID()) {
            CFStringRef primary = (CFStringRef)CFDictionaryGetValue(
                global, CFSTR("PrimaryInterface"));
            if (primary && CFGetTypeID(primary) == CFStringGetTypeID()) {
                CFStringGetCString(primary, out, (CFIndex)out_len, kCFStringEncodingUTF8);
            }
        }
        CFRelease(global);
    }
}

static MMNetInterfaceType mm_interface_type_for_bsd(MMSystemMonitor *m,
                                                    const char *bsd_name,
                                                    const char *wifi_name,
                                                    double now_uptime) {
    if (!bsd_name || bsd_name[0] == '\0' || strcmp(bsd_name, "-") == 0) {
        return MM_INTERFACE_TYPE_UNKNOWN;
    }
    MMNetInterfaceType cached = MM_INTERFACE_TYPE_UNKNOWN;
    if (mm_interface_type_cache_lookup(&m->interface_type_cache, bsd_name,
                                       now_uptime, &cached)) {
        return cached;
    }
    MMNetInterfaceType result = MM_INTERFACE_TYPE_UNKNOWN;
    bool authoritative = false;
    CFArrayRef interfaces = SCNetworkInterfaceCopyAll();
    if (interfaces) {
        CFIndex count = CFArrayGetCount(interfaces);
        for (CFIndex i = 0; i < count; i++) {
            SCNetworkInterfaceRef iface =
                (SCNetworkInterfaceRef)CFArrayGetValueAtIndex(interfaces, i);
            CFStringRef bsd = SCNetworkInterfaceGetBSDName(iface);
            if (!bsd) continue;
            char name_buf[32];
            if (!CFStringGetCString(bsd, name_buf, sizeof(name_buf), kCFStringEncodingUTF8)) continue;
            if (strcmp(name_buf, bsd_name) != 0) continue;
            CFStringRef type = SCNetworkInterfaceGetInterfaceType(iface);
            if (type && CFStringCompare(type, kSCNetworkInterfaceTypeIEEE80211, 0) == kCFCompareEqualTo) {
                result = MM_INTERFACE_TYPE_WIFI;
                authoritative = true;
            } else if (type && CFStringCompare(type, kSCNetworkInterfaceTypeEthernet, 0) == kCFCompareEqualTo) {
                result = MM_INTERFACE_TYPE_ETHERNET;
                authoritative = true;
            } else if (type && CFStringCompare(type, kSCNetworkInterfaceTypeWWAN, 0) == kCFCompareEqualTo) {
                result = MM_INTERFACE_TYPE_CELLULAR;
                authoritative = true;
            } else {
                // Entry exists but its type is missing/unrecognized:
                // Other for now, short TTL via the cache policy.
                result = MM_INTERFACE_TYPE_OTHER;
                authoritative = type != NULL;
            }
            break;
        }
        CFRelease(interfaces);
    }
    if (result == MM_INTERFACE_TYPE_UNKNOWN) {
        // Fallback when SystemConfiguration has no entry yet (e.g. a
        // just-plugged USB Ethernet, or VPN-only): the Wi-Fi interface
        // name is known exactly from CoreWLAN. Fallbacks are cached
        // only briefly so registration can replace them.
        if (wifi_name && wifi_name[0] != '\0' && strcmp(bsd_name, wifi_name) == 0) {
            result = MM_INTERFACE_TYPE_WIFI;
        } else if (strncmp(bsd_name, "pdp_ip", 6) == 0) {
            result = MM_INTERFACE_TYPE_CELLULAR;
        } else {
            result = MM_INTERFACE_TYPE_OTHER;
        }
        authoritative = false;
    }
    mm_interface_type_cache_store(&m->interface_type_cache, bsd_name, result,
                                  authoritative, now_uptime);
    return result;
}

static void mm_refresh_network_ip(MMSystemMonitor *m, bool use_physical, double now_uptime) {
    m->last_ip_uptime = now_uptime;
    m->snap.networkIPLookupAvailable = false;
    m->snap.networkHasIPv4 = false;
    char primary_iface[32];
    mm_primary_interface_name(primary_iface, sizeof(primary_iface));
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) != 0 || !ifaddr) return;
    m->snap.networkIPLookupAvailable = true;

    char best_iface[32] = "-", best_ip[64] = "-";
    int best_tier = -1;
    uint64_t best_traffic = 0;

    char best_wifi_ip[64] = "-";
    int best_wifi_tier = -1;

    char best_eth_iface[32] = "-", best_eth_ip[64] = "-";
    uint64_t best_eth_traffic = 0;

    const unsigned int req_flags = (unsigned int)(IFF_UP | IFF_RUNNING);
    const unsigned int lo_flag = (unsigned int)IFF_LOOPBACK;
    char host[NI_MAXHOST];

    for (struct ifaddrs *p = ifaddr; p != NULL; p = p->ifa_next) {
        if (!p->ifa_name || !p->ifa_addr) continue;
        if ((p->ifa_flags & lo_flag) != 0 || (p->ifa_flags & req_flags) != req_flags) continue;
        if (p->ifa_addr->sa_family != AF_INET) continue;

        host[0] = '\0';
        if (getnameinfo(p->ifa_addr, (socklen_t)p->ifa_addr->sa_len, host, (socklen_t)sizeof(host), NULL, 0, NI_NUMERICHOST) != 0) {
            continue;
        }
        bool is_ll = (strncmp(host, "169.254.", 8) == 0);
        bool is_phys = mm_is_physical_iface(p->ifa_name);
        int tier = (is_phys && !is_ll) ? 2 : (!is_ll ? 1 : 0);
        // The default-route interface wins over the traffic heuristic, so
        // an Ethernet primary is not masked by a busier-looking Wi-Fi.
        if (!is_ll && primary_iface[0] != '\0' && strcmp(p->ifa_name, primary_iface) == 0) {
            tier = 3;
        }

        if (m->snap.wifiInterface[0] != '\0' && strcmp(p->ifa_name, m->snap.wifiInterface) == 0) {
            int wtier = is_ll ? 0 : 1;
            if (wtier > best_wifi_tier) {
                best_wifi_tier = wtier;
                strncpy(best_wifi_ip, host, sizeof(best_wifi_ip) - 1);
                best_wifi_ip[sizeof(best_wifi_ip) - 1] = '\0';
            }
        }

        uint64_t traffic = 0;
        for (int i = 0; i < m->net_iface_count; i++) {
            MMNetIfaceEntry *e = &m->net_ifaces[i];
            if (e->seen_this_tick && (!use_physical || e->is_physical) && strcmp(e->name, p->ifa_name) == 0) {
                traffic = e->curr_in + e->curr_out;
                break;
            }
        }
        if (tier > best_tier || (tier == best_tier && traffic >= best_traffic)) {
            best_tier = tier; best_traffic = traffic;
            strncpy(best_iface, p->ifa_name, sizeof(best_iface) - 1); best_iface[sizeof(best_iface) - 1] = '\0';
            strncpy(best_ip, host, sizeof(best_ip) - 1); best_ip[sizeof(best_ip) - 1] = '\0';
        }

        // Best Ethernet interface regardless of primary, for the
        // both-connected display. Type comes from SystemConfiguration
        // (cached), not from the interface name.
        if (!is_ll && is_phys &&
            mm_interface_type_for_bsd(m, p->ifa_name, m->snap.wifiInterface,
                                      now_uptime) == MM_INTERFACE_TYPE_ETHERNET &&
            traffic >= best_eth_traffic) {
            best_eth_traffic = traffic;
            strncpy(best_eth_iface, p->ifa_name, sizeof(best_eth_iface) - 1);
            best_eth_iface[sizeof(best_eth_iface) - 1] = '\0';
            strncpy(best_eth_ip, host, sizeof(best_eth_ip) - 1);
            best_eth_ip[sizeof(best_eth_ip) - 1] = '\0';
        }
    }
    freeifaddrs(ifaddr);
    m->snap.networkHasIPv4 = strcmp(best_ip, "-") != 0;
    strncpy(m->snap.netInterface, best_iface, sizeof(m->snap.netInterface) - 1);
    m->snap.netInterface[sizeof(m->snap.netInterface) - 1] = '\0';
    strncpy(m->snap.netIPAddress, best_ip, sizeof(m->snap.netIPAddress) - 1);
    m->snap.netIPAddress[sizeof(m->snap.netIPAddress) - 1] = '\0';
    const char *wifi_ip = m->snap.wifiConnected ? best_wifi_ip : "-";
    strncpy(m->snap.wifiIPAddress, wifi_ip, sizeof(m->snap.wifiIPAddress) - 1);
    m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';

    m->snap.ethConnected = (strcmp(best_eth_iface, "-") != 0);
    strncpy(m->snap.ethInterface, best_eth_iface, sizeof(m->snap.ethInterface) - 1);
    m->snap.ethInterface[sizeof(m->snap.ethInterface) - 1] = '\0';
    strncpy(m->snap.ethIPAddress, best_eth_ip, sizeof(m->snap.ethIPAddress) - 1);
    m->snap.ethIPAddress[sizeof(m->snap.ethIPAddress) - 1] = '\0';
    m->snap.ethLinkSpeedBps = 0.0;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (!e->seen_this_tick) continue;
        if (strcmp(e->name, best_eth_iface) == 0) {
            m->snap.ethLinkSpeedBps = (double)e->baudrate;
        }
    }
}

// commit_baseline=false (warmup) computes the rate against the existing
// baseline without moving it, so the next timer point still averages over
// its full 2s interval instead of the 1.5s remainder after the warmup.
// Rate/session accounting is the pure per-interface state machine in
// CoreHelpers.c: wake, long/short intervals, interface-set changes, and
// counter resets make the rate unavailable (N/A + NaN gap) while session
// segments are preserved, never a fabricated 0 B/s.
static uint64_t mm_network_identity(uint16_t index, const char *name) {
    uint64_t hash = 1469598103934665603ULL;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        hash ^= *p;
        hash *= 1099511628211ULL;
    }
    uint64_t identity = hash ^ ((uint64_t)index << 48) ^ (uint64_t)index;
    return identity != 0 ? identity : 1;
}

static void mm_update_network(MMSystemMonitor *m,
                              bool refresh_ip,
                              bool push_history,
                              bool replace_last,
                              bool commit_baseline,
                              double now_uptime) {
    m->snap.networkAvailable = false;
    m->snap.networkRateAvailable = false;
    int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;
    bool parse_ok = true;
    bool ip_refreshed = false;

    if (!m->net_sysctl_buf) {
        if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || len == 0) {
            parse_ok = false;
            goto finish_history;
        }
        size_t cap = len * 2;
        if (cap < 16384) cap = 16384;
        m->net_sysctl_buf = (uint8_t *)malloc(cap);
        if (!m->net_sysctl_buf) {
            parse_ok = false;
            goto finish_history;
        }
        m->net_sysctl_cap = cap;
    }
    len = m->net_sysctl_cap;
    int rc = sysctl(mib, 6, m->net_sysctl_buf, &len, NULL, 0);
    if (rc != 0 && errno == ENOMEM) {
        size_t needed = 0;
        if (sysctl(mib, 6, NULL, &needed, NULL, 0) != 0 || needed == 0) {
            parse_ok = false;
            goto finish_history;
        }
        uint8_t *nb = (uint8_t *)realloc(m->net_sysctl_buf, needed * 2);
        if (!nb) {
            parse_ok = false;
            goto finish_history;
        }
        m->net_sysctl_buf = nb;
        m->net_sysctl_cap = needed * 2;
        len = m->net_sysctl_cap;
        rc = sysctl(mib, 6, m->net_sysctl_buf, &len, NULL, 0);
    }
    if (rc != 0 || len == 0) {
        parse_ok = false;
        goto finish_history;
    }

    for (int i = 0; i < m->net_iface_count; i++) {
        m->net_ifaces[i].seen_this_tick = false;
    }
    const uint32_t req_flags = (uint32_t)(IFF_UP | IFF_RUNNING);
    const uint32_t lo_flag = (uint32_t)IFF_LOOPBACK;
    bool has_physical = false;
    size_t offset = 0;
    while (offset < len) {
        // NET_RT_IFLIST2 interleaves RTM_IFINFO2 records with much
        // smaller address/multicast records (ifa_msghdr is 20 bytes,
        // if_msghdr 112): read only the common msglen/type prefix
        // first and skip non-IFINFO2 records by msglen. Requiring
        // every record to hold a full if_msghdr rejected the first
        // address record and failed the whole enumeration (PR #25
        // regression: counters unavailable, IP refresh never ran).
        if (len - offset < 4) {
            parse_ok = false;
            break;
        }
        uint16_t msglen = 0;
        uint8_t msgtype = 0;
        memcpy(&msglen, m->net_sysctl_buf + offset, sizeof(msglen));
        memcpy(&msgtype, m->net_sysctl_buf + offset + 3, sizeof(msgtype));
        if (!mm_network_record_is_valid(len - offset, msglen,
                                        msgtype == RTM_IFINFO2,
                                        sizeof(struct if_msghdr2))) {
            // A truncated/malformed record means the enumeration is
            // partial; never present it as a complete counter set.
            parse_ok = false;
            break;
        }
        if (msgtype == RTM_IFINFO2) {
            struct if_msghdr2 if2m;
            memcpy(&if2m, m->net_sysctl_buf + offset, sizeof(if2m));
            uint32_t flags = (uint32_t)if2m.ifm_flags;
            if ((flags & lo_flag) == 0 &&
                (flags & req_flags) == req_flags) {
                if (if2m.ifm_index == 0) {
                    parse_ok = false;
                    break;
                }
                MMNetIfaceEntry *e = mm_find_or_add_iface(
                    m, if2m.ifm_index, now_uptime);
                if (!e) {
                    parse_ok = false;
                    break;
                }
                if (e->seen_this_tick) {
                    parse_ok = false;
                    break;
                }
                e->seen_this_tick = true;
                e->curr_in = if2m.ifm_data.ifi_ibytes;
                e->curr_out = if2m.ifm_data.ifi_obytes;
                e->baudrate = if2m.ifm_data.ifi_baudrate;
                // Physical = en*/pdp_ip* name, or an authoritative
                // SystemConfiguration Ethernet/Wi-Fi/cellular type.
                // Name-only classification is a documented limit for
                // not-yet-registered adapters.
                if (!e->is_physical) {
                    MMNetInterfaceType type = mm_interface_type_for_bsd(
                        m, e->name, m->snap.wifiInterface, now_uptime);
                    e->is_physical =
                        type == MM_INTERFACE_TYPE_ETHERNET ||
                        type == MM_INTERFACE_TYPE_WIFI ||
                        type == MM_INTERFACE_TYPE_CELLULAR;
                }
                if (e->is_physical) has_physical = true;
            }
        }
        offset += msglen;
    }
    if (!parse_ok) goto finish_history;

    if (refresh_ip) {
        mm_refresh_network_ip(m, has_physical, now_uptime);
        ip_refreshed = true;
    }

    MMNetworkInterfaceSample samples[MM_MAX_NETWORK_INTERFACES];
    int sample_count = 0;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (!e->seen_this_tick) continue;
        if (has_physical && !e->is_physical) continue;
        if (sample_count >= MM_MAX_NETWORK_INTERFACES) {
            parse_ok = false;
            break;
        }
        samples[sample_count].identity =
            mm_network_identity(e->index, e->name);
        samples[sample_count].in_bytes = e->curr_in;
        samples[sample_count].out_bytes = e->curr_out;
        sample_count++;
    }
    if (!parse_ok) goto finish_history;
    if (sample_count == 0) {
        m->snap.networkAvailable = true;
        m->snap.networkRateAvailable = false;
        m->snap.networkUnavailableReason = MM_NETWORK_REASON_NO_INTERFACE;
        m->snap.netInBps = m->snap.netOutBps = 0.0;
        m->snap.ethInBps = m->snap.ethOutBps = 0.0;
        m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
        if (commit_baseline) {
            mm_network_state_invalidate_rate(&m->network_state);
            m->last_net_uptime = now_uptime;
        }
        goto finish_history;
    }

    MMNetworkResult result;
    if (!mm_network_state_update(&m->network_state, samples, sample_count,
                                 now_uptime, commit_baseline, &result)) {
        parse_ok = false;
        goto finish_history;
    }
    m->snap.networkAvailable = true;
    m->snap.networkRateAvailable = result.rate_available;
    m->snap.networkUnavailableReason = result.unavailable_reason;
    m->snap.netInBps = result.in_bps;
    m->snap.netOutBps = result.out_bps;
    m->snap.netSessionInBytes = result.session_in_bytes;
    m->snap.netSessionOutBytes = result.session_out_bytes;
    m->snap.ethInBps = m->snap.ethOutBps = 0.0;
    m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
    if (result.rate_available) {
        double elapsed = now_uptime -
            (commit_baseline ? m->last_net_uptime : m->last_net_uptime);
        // last_net_uptime still holds the baseline time here; the
        // state machine already validated the interval.
        if (elapsed >= 0.1 && elapsed <= 15.0) {
            for (int i = 0; i < m->net_iface_count; i++) {
                MMNetIfaceEntry *e = &m->net_ifaces[i];
                if (!e->seen_this_tick || !e->has_prev) continue;
                if (has_physical && !e->is_physical) continue;
                if (e->curr_in < e->prev_in || e->curr_out < e->prev_out) {
                    continue;
                }
                double in_bps = (double)(e->curr_in - e->prev_in) / elapsed;
                double out_bps =
                    (double)(e->curr_out - e->prev_out) / elapsed;
                if (m->snap.ethConnected &&
                    strcmp(e->name, m->snap.ethInterface) == 0) {
                    m->snap.ethInBps = in_bps;
                    m->snap.ethOutBps = out_bps;
                }
                if (m->snap.wifiConnected &&
                    strcmp(e->name, m->snap.wifiInterface) == 0) {
                    m->snap.wifiInBps = in_bps;
                    m->snap.wifiOutBps = out_bps;
                }
            }
        }
    }
    if (commit_baseline) {
        for (int i = 0; i < m->net_iface_count; i++) {
            MMNetIfaceEntry *e = &m->net_ifaces[i];
            if (e->seen_this_tick && (!has_physical || e->is_physical)) {
                e->prev_in = e->curr_in;
                e->prev_out = e->curr_out;
                e->has_prev = true;
            } else if (!e->seen_this_tick) {
                e->has_prev = false;
            }
        }
        m->last_net_uptime = now_uptime;
    }

finish_history:
    if (!parse_ok) {
        // Address lookup is independent of counter enumeration: a
        // counter failure must not masquerade as "Address lookup
        // failed" when getifaddrs was never attempted. Partial
        // counter data is cleared first so it cannot steer the
        // traffic/link-speed heuristics.
        if (refresh_ip && !ip_refreshed) {
            for (int i = 0; i < m->net_iface_count; i++) {
                m->net_ifaces[i].seen_this_tick = false;
            }
            mm_refresh_network_ip(m, false, now_uptime);
        }
        m->snap.networkAvailable = false;
        m->snap.networkRateAvailable = false;
        m->snap.networkUnavailableReason =
            MM_NETWORK_REASON_ENUMERATION_FAILED;
        m->snap.netInBps = m->snap.netOutBps = 0.0;
        m->snap.ethInBps = m->snap.ethOutBps = 0.0;
        m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
        if (commit_baseline) {
            mm_network_state_invalidate_rate(&m->network_state);
        }
    }
    bool rate_ok = m->snap.networkAvailable && m->snap.networkRateAvailable;
    if (push_history) {
        int c_in = m->snap.netHistoryCount;
        int c_out = m->snap.netHistoryCount;
        mm_history_push(m->snap.netInHistory, &c_in,
                        rate_ok ? m->snap.netInBps : NAN);
        mm_history_push(m->snap.netOutHistory, &c_out,
                        rate_ok ? m->snap.netOutBps : NAN);
        m->snap.netHistoryCount = c_in;
    } else if (replace_last && m->snap.netHistoryCount > 0) {
        int idx = m->snap.netHistoryCount - 1;
        m->snap.netInHistory[idx] = rate_ok ? m->snap.netInBps : NAN;
        m->snap.netOutHistory[idx] = rate_ok ? m->snap.netOutBps : NAN;
    }
}
// MARK: - Top processes

static void mm_insert_top(MMProcessItem *list, int *count, int limit, const MMProcessItem *item, bool by_cpu) {
    double key = by_cpu ? item->cpuPercent : item->memoryMB;
    if (*count == limit) {
        double last_key = by_cpu ? list[*count - 1].cpuPercent : list[*count - 1].memoryMB;
        if (key <= last_key) return;
    }
    int idx = *count;
    for (int i = 0; i < *count; i++) {
        double k = by_cpu ? list[i].cpuPercent : list[i].memoryMB;
        if (key > k) { idx = i; break; }
    }
    int new_count = (*count < limit) ? (*count + 1) : limit;
    if (idx < new_count - 1) {
        memmove(&list[idx + 1], &list[idx], (size_t)(new_count - 1 - idx) * sizeof(MMProcessItem));
    }
    if (idx < limit) list[idx] = *item;
    *count = new_count;
}

static bool mm_fetch_proc_name(pid_t pid, char *out, size_t out_len) {
    out[0] = '\0';
    char tmp[256] = {0};
    proc_name(pid, tmp, (uint32_t)sizeof(tmp));
    if (tmp[0] != '\0') {
        strncpy(out, tmp, out_len - 1); out[out_len - 1] = '\0';
        return true;
    }
    char path_buf[PROC_PIDPATHINFO_MAXSIZE];
    int len = proc_pidpath(pid, path_buf, (uint32_t)sizeof(path_buf));
    if (len > 0) {
        path_buf[(size_t)len < sizeof(path_buf) ? (size_t)len : sizeof(path_buf) - 1] = '\0';
        const char *slash = strrchr(path_buf, '/');
        const char *base = slash ? (slash + 1) : path_buf;
        if (base[0] != '\0') {
            strncpy(out, base, out_len - 1); out[out_len - 1] = '\0';
            return true;
        }
    }
    return false;
}

// min_interval: a timer sample landing shortly after the drawer warmup
// would replace its reading with a CPU% averaged over a fraction of a
// second. Skipping it (baseline untouched) lets the next tick average over
// the full elapsed time. Drawer/warmup calls pass a small minimum instead.
static void mm_update_processes(MMSystemMonitor *m, double now_uptime, double min_interval) {
    if (m->last_proc_uptime > 0.0 && (now_uptime - m->last_proc_uptime) < min_interval) return;
    uint64_t now_mach = mach_absolute_time();
    uint64_t prev_mach = m->last_proc_mach_time;
    double elapsed_uptime = (m->last_proc_uptime > 0.0) ? (now_uptime - m->last_proc_uptime) : 0.0;
    // Baselines advance only after proc_listpids succeeds below.

    bool valid_delta = (prev_mach > 0 && now_mach > prev_mach && elapsed_uptime >= 0.1 && elapsed_uptime <= 15.0);
    double dt_mach = valid_delta ? (double)(now_mach - prev_mach) : 0.0;

    uint32_t list_type = m->is_root ? (uint32_t)PROC_ALL_PIDS : (uint32_t)PROC_UID_ONLY;
    uint32_t list_arg  = m->is_root ? 0u : m->current_uid;

    m->snap.processesScopeAllUsers = m->is_root;
    int est_bytes = proc_listpids(list_type, list_arg, NULL, 0);
    if (est_bytes <= 0) {
        m->snap.processesAvailable = false;
        m->snap.processCPURankingAvailable = false;
        m->snap.topCPUCount = m->snap.topRAMCount = 0;
        return;
    }

    size_t needed = ((size_t)est_bytes / sizeof(pid_t)) * 2;
    if (needed < 64) needed = 64;
    if (m->pids_buf_cap < needed) {
        pid_t *nb = (pid_t *)realloc(m->pids_buf, needed * sizeof(pid_t));
        if (!nb) {
            m->snap.processesAvailable = false;
            m->snap.processCPURankingAvailable = false;
            m->snap.topCPUCount = m->snap.topRAMCount = 0;
            return;
        }
        m->pids_buf = nb;
        m->pids_buf_cap = needed;
    }

    int ret_bytes = proc_listpids(list_type, list_arg, m->pids_buf, (int)(m->pids_buf_cap * sizeof(pid_t)));
    if (ret_bytes <= 0) {
        m->snap.processesAvailable = false;
        m->snap.processCPURankingAvailable = false;
        m->snap.topCPUCount = m->snap.topRAMCount = 0;
        return;
    }
    m->snap.processesAvailable = true;
    m->last_proc_mach_time = now_mach;
    m->last_proc_uptime = now_uptime;
    size_t actual_count = (size_t)ret_bytes / sizeof(pid_t);
    if (actual_count > m->pids_buf_cap) actual_count = m->pids_buf_cap;

    uint32_t prev_gen = m->proc_gen;
    uint32_t curr_gen = prev_gen + 1;
    if (curr_gen == 0) curr_gen = 1;
    m->proc_gen = curr_gen;

    MMProcessItem top_cpu[MM_MAX_TOP_PROCS];
    MMProcessItem top_ram[MM_MAX_TOP_PROCS];
    int top_cpu_n = 0, top_ram_n = 0;
    int measured_cpu_n = 0;
    double max_cpu_pct = (double)m->snap.coreCount * 100.0;

    for (size_t i = 0; i < actual_count; i++) {
        pid_t pid = m->pids_buf[i];
        if (pid <= 0) continue;

        struct rusage_info_v4 ru;
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ru) != 0) continue;

        uint64_t start_abstime = ru.ri_proc_start_abstime;
        uint64_t total_mach = ru.ri_user_time + ru.ri_system_time;

        bool found_prev = false;
        MMProcEntry *entry = mm_proc_table_upsert(m, pid, curr_gen, prev_gen, &found_prev);
        if (!entry) continue;

        double cpu_pct = 0.0;
        bool measured = false;
        if (found_prev && entry->start_abstime == start_abstime) {
            if (dt_mach > 0.0 && total_mach >= entry->total_mach_time) {
                cpu_pct = mm_clamp(((double)(total_mach - entry->total_mach_time) / dt_mach) * 100.0, 0.0, max_cpu_pct);
                measured = true;
            }
        } else if (entry->name[0] == '\0' || !found_prev) {
            if (!mm_fetch_proc_name(pid, entry->name, sizeof(entry->name))) {
                // Keep the process in the ranking under its PID rather
                // than silently dropping it and biasing the top list.
                snprintf(entry->name, sizeof(entry->name), "PID %d",
                         (int)pid);
            }
        }
        if (measured) measured_cpu_n++;

        entry->start_abstime = start_abstime;
        entry->total_mach_time = total_mach;
        entry->gen = curr_gen;

        uint64_t mem_bytes = (ru.ri_phys_footprint > 0) ? ru.ri_phys_footprint : ru.ri_resident_size;
        MMProcessItem item;
        item.pid = pid;
        memcpy(item.name, entry->name, sizeof(item.name));
        item.memoryMB = (double)mem_bytes / 1048576.0;
        item.cpuPercent = cpu_pct;

        mm_insert_top(top_cpu, &top_cpu_n, MM_MAX_TOP_PROCS, &item, true);
        mm_insert_top(top_ram, &top_ram_n, MM_MAX_TOP_PROCS, &item, false);
    }

    // CPU ranking is unavailable until a valid delta measured at
    // least one process; unmeasured zeros are not a ranking. Memory
    // ranking remains available from the same sample.
    m->snap.processCPURankingAvailable = valid_delta && measured_cpu_n > 0;
    m->snap.topCPUCount = m->snap.processCPURankingAvailable ? top_cpu_n : 0;
    if (m->snap.topCPUCount > 0) {
        memcpy(m->snap.topCPU, top_cpu,
               (size_t)m->snap.topCPUCount * sizeof(MMProcessItem));
    }
    m->snap.topRAMCount = top_ram_n;
    if (top_ram_n > 0) memcpy(m->snap.topRAM, top_ram, (size_t)top_ram_n * sizeof(MMProcessItem));
}

// Record one power-history point for an actual power update. Callers
// invoke this only when mm_update_power() just ran on a history-bearing
// sample (launch/wake or the scheduled 5-6 s power cadence), never on
// every 2 s UI tick and never for the popover-open force refresh
// (push_history == false), so points are not duplicated 2-3x and the
// off-cadence refresh does not advance the relock failure count.
static void mm_record_power_history(MMSystemMonitor *m) {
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

// MARK: - Public Entry Points

void mm_monitor_sample_light(MMSystemMonitor *m, bool force_sensors,
                             int thermal_state_raw,
                             MMMonitorSnapshot *out_snap) {
    if (!m) return;
    m->current_thermal_state = thermal_state_raw;
    double now = mm_uptime_seconds();
    // Keep all 4 sparkline histories continuously populated on the same 2s grid
    // while skipping heavy/UI-only work (CoreWLAN, configd/IP, Disk, Processes).
    mm_update_cpu(m, true, now);
    mm_update_gpu(m, true);
    mm_update_memory(m, true);
    mm_update_network(m, false, true, false, true, now);

    if (force_sensors || m->light_tick_count == 0 || (now - m->last_temp_uptime) >= 6.0) {
        mm_update_temperature(m);
        mm_update_fan(m);
        m->last_temp_uptime = now;
    }
    bool power_updated = force_sensors || m->light_tick_count == 0 ||
        (now - m->last_power_uptime) >= 6.0;
    if (power_updated) {
        mm_update_power(m);
        m->last_power_uptime = now;
        mm_record_power_history(m);
    }
    m->light_tick_count++;
    if (out_snap) *out_snap = m->snap;
}

void mm_monitor_sample_full(MMSystemMonitor *m,
                            bool force_all,
                            bool include_processes,
                            bool push_history,
                            int thermal_state_raw,
                            MMMonitorSnapshot *out_snap) {
    if (!m) return;
    m->current_thermal_state = thermal_state_raw;
    double now = mm_uptime_seconds();
    bool refresh_ip = force_all
        // Retry missing IPv4 at most every 4s (offline / IPv6-only networks
        // would otherwise query configd and getifaddrs on every 2s tick).
        || (strcmp(m->snap.netIPAddress, "-") == 0 && (now - m->last_ip_uptime) >= 4.0)
        || (m->snap.wifiConnected && strcmp(m->snap.wifiIPAddress, "-") == 0 &&
            (now - m->last_ip_uptime) >= 4.0)
        || (now - m->last_ip_uptime) >= 15.0;
    bool refresh_disk = force_all || (now - m->last_disk_uptime) >= 30.0;

    mm_update_cpu(m, push_history, now);
    mm_update_gpu(m, push_history);
    mm_update_memory(m, push_history);
    mm_update_network(m, refresh_ip, push_history, false, true, now);

    if (force_all || (now - m->last_temp_uptime) >= 4.0) {
        mm_update_temperature(m);
        mm_update_fan(m);
        m->last_temp_uptime = now;
    }
    bool power_updated = force_all || (now - m->last_power_uptime) >= 5.0;
    if (power_updated) {
        mm_update_power(m);
        m->last_power_uptime = now;
        if (push_history) {
            mm_record_power_history(m);
        }
    }
    if (refresh_disk) {
        mm_update_disk(m);
        m->last_disk_uptime = now;
    }
    if (include_processes) {
        mm_update_processes(m, now, 1.0);
    }

    if (out_snap) *out_snap = m->snap;
}

void mm_monitor_sample_network_warmup(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    double now = mm_uptime_seconds();
    // Update live net rate and overwrite the latest point in-place without adding extra points
    mm_update_network(m, false, false, true, false, now);
    if (out_snap) *out_snap = m->snap;
}

void mm_monitor_sample_processes(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    double now = mm_uptime_seconds();
    mm_update_processes(m, now, 0.1);
    if (out_snap) *out_snap = m->snap;
}

void mm_monitor_sample_disk_detail(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    double now = mm_uptime_seconds();
    mm_update_disk_io(m, now);
    // Throttle by last attempt, not success: a failing match must not
    // rerun the IOKit search every tick, and reopening the Disk page must
    // not bypass the throttle. last_smart_uptime starts at -1000, so the
    // first attempt still runs immediately.
    if ((now - m->last_smart_uptime) >= 60.0) {
        mm_update_disk_smart(m);
        m->last_smart_uptime = now;
    }
    if (out_snap) *out_snap = m->snap;
}
