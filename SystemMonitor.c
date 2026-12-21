#include "SystemMonitor.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOBlockStorageDriver.h>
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
#define MM_MAX_TEMP_SVCS  4
#define MM_MAX_SMC_TEMP_DIAG_KEYS 128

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
// "power unavailable" instead of a launch failure. This is the same
// "Energy Model" channel group powermetrics and macmon read; energy is
// cumulative, so power is delta-energy / delta-time.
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

typedef struct {
    char      name[128];
    CFTypeRef service;
} MMSensorCandidate;

struct MMSystemMonitor {
    MMMonitorSnapshot snap;

    mach_port_t host_port;
    double      vm_page_size;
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
    bool            has_prev_net;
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
    double   last_gpu_retry_uptime;

    // Disk live I/O baseline (session baseline captured once at launch)
    bool     has_disk_session_base;
    uint64_t disk_session_base_read;
    uint64_t disk_session_base_write;
    bool     has_prev_disk_io;
    uint64_t disk_prev_read;
    uint64_t disk_prev_write;
    double   last_disk_io_uptime;

    // Locked power history source (0 = unset, 1 = SMC PSTR, 2 = IOReport SoC)
    int      power_history_source;

    // Cached IOKit services
    io_service_t gpu_service;
    io_connect_t smc_conn;
    int          smc_fan_count;
    char         smc_temp_diag_keys[MM_MAX_SMC_TEMP_DIAG_KEYS][5];
    int          smc_temp_diag_key_count;
    double       last_smc_temp_diag_uptime;
    bool         logged_temp_ok;
    bool         logged_fan_ok;
    bool         logged_gpu_ok;
    bool         logged_power_ok;
    double       smc_fan_max_rpm[10];

    // Cached IOHID temperature client (max 4 evenly spread sensors -> less hidd IPC)
    CFTypeRef                hid_client;
    CFTypeRef                temp_services[MM_MAX_TEMP_SVCS];
    int                      temp_service_count;
    CFTypeRef                gpu_temp_services[MM_MAX_TEMP_SVCS];
    int                      gpu_temp_service_count;
    MMIOHIDCopyEventFunc     hid_copy_event;
    MMIOHIDGetFloatValueFunc hid_get_float_value;

    // IOReport Energy Model subscription (SoC power on desktop)
    void                                  *ioreport_subscription;
    CFMutableDictionaryRef                 ioreport_subbed_channels;
    CFDictionaryRef                        ioreport_prev_sample;
    double                                 ioreport_prev_uptime;
    MMIOReportCreateSamplesFunc            ioreport_create_samples;
    MMIOReportCreateSamplesDeltaFunc       ioreport_create_samples_delta;
    MMIOReportChannelGetStringFunc         ioreport_channel_name;
    MMIOReportChannelGetStringFunc         ioreport_channel_unit;
    MMIOReportSimpleGetIntegerValueFunc    ioreport_simple_value;
};

static inline double mm_uptime_seconds(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

static bool mm_is_physical_iface(const char *name) {
    return (strncmp(name, "en", 2) == 0) || (strncmp(name, "pdp_ip", 6) == 0);
}

static int mm_sensor_cmp(const void *pa, const void *pb) {
    return mm_natural_cmp(((const MMSensorCandidate *)pa)->name,
                          ((const MMSensorCandidate *)pb)->name);
}

static bool mm_cfnumber_to_double(CFTypeRef ref, double *out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)ref, kCFNumberDoubleType, out);
}

static bool mm_cfnumber_to_int64(CFTypeRef ref, int64_t *out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, out);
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

static void mm_setup_ioreport(MMSystemMonitor *m);
static void mm_setup_smc_fan(MMSystemMonitor *m);

static void mm_setup_hid_temp_client(MMSystemMonitor *m) {
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!handle) {
        const char *err = dlerror();
        os_log_info(mm_log(), "IOKit dlopen failed for IOHID temperature: %{public}s",
                    err ? err : "unknown");
        return;
    }

    MMIOHIDCreateFunc create_fn = (MMIOHIDCreateFunc)dlsym(handle, "IOHIDEventSystemClientCreate");
    MMIOHIDSetMatchingFunc set_matching_fn = (MMIOHIDSetMatchingFunc)dlsym(handle, "IOHIDEventSystemClientSetMatching");
    MMIOHIDCopyServicesFunc copy_services_fn = (MMIOHIDCopyServicesFunc)dlsym(handle, "IOHIDEventSystemClientCopyServices");
    MMIOHIDCopyPropertyFunc copy_prop_fn = (MMIOHIDCopyPropertyFunc)dlsym(handle, "IOHIDServiceClientCopyProperty");
    m->hid_copy_event = (MMIOHIDCopyEventFunc)dlsym(handle, "IOHIDServiceClientCopyEvent");
    m->hid_get_float_value = (MMIOHIDGetFloatValueFunc)dlsym(handle, "IOHIDEventGetFloatValue");

    if (!create_fn || !set_matching_fn || !copy_services_fn || !copy_prop_fn ||
        !m->hid_copy_event || !m->hid_get_float_value) {
        os_log_info(mm_log(), "IOHID private symbols unavailable; SoC temperature disabled");
        return;
    }

    CFTypeRef client = create_fn(kCFAllocatorDefault);
    if (!client) return;

    int page_val = 0xff00, usage_val = 5;
    CFNumberRef page_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page_val);
    CFNumberRef usage_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage_val);
    const void *keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    const void *vals[2] = { page_num, usage_num };
    CFDictionaryRef matching = CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    if (matching) set_matching_fn(client, matching);
    if (matching) CFRelease(matching);
    if (page_num) CFRelease(page_num);
    if (usage_num) CFRelease(usage_num);
    m->hid_client = client;

    CFArrayRef services = copy_services_fn(client);
    if (!services) return;
    CFIndex total = CFArrayGetCount(services);
    if (total <= 0) {
        CFRelease(services);
        return;
    }

    MMSensorCandidate *die_list  = (MMSensorCandidate *)calloc((size_t)total, sizeof(MMSensorCandidate));
    MMSensorCandidate *mtr_list  = (MMSensorCandidate *)calloc((size_t)total, sizeof(MMSensorCandidate));
    MMSensorCandidate *filt_list = (MMSensorCandidate *)calloc((size_t)total, sizeof(MMSensorCandidate));
    MMSensorCandidate *gpu_list  = (MMSensorCandidate *)calloc((size_t)total, sizeof(MMSensorCandidate));
    int die_n = 0, mtr_n = 0, filt_n = 0, gpu_n = 0;

    if (die_list && mtr_list && filt_list && gpu_list) {
        for (CFIndex i = 0; i < total; i++) {
            CFTypeRef svc = CFArrayGetValueAtIndex(services, i);
            if (!svc) continue;
            char product[128] = {0};
            CFTypeRef prop = copy_prop_fn(svc, CFSTR("Product"));
            if (prop) {
                if (CFGetTypeID(prop) == CFStringGetTypeID()) {
                    CFStringGetCString((CFStringRef)prop, product, (CFIndex)sizeof(product), kCFStringEncodingUTF8);
                }
                CFRelease(prop);
            }
            // Temporary read-only thermal inventory diagnostic. This logs every
            // IOHID temperature service before the normal selection filters run.
            // It does not retain additional services or change displayed values.
            double diagnostic_temp = NAN;
            bool diagnostic_has_temp = false;
            if (m->hid_copy_event && m->hid_get_float_value) {
                CFTypeRef diagnostic_event = m->hid_copy_event(
                    svc, 15 /* kHIDEventTypeTemperature */, 0, 0);
                if (diagnostic_event) {
                    diagnostic_temp = m->hid_get_float_value(
                        diagnostic_event, (15u << 16) /* temperature field */);
                    diagnostic_has_temp = isfinite(diagnostic_temp);
                    CFRelease(diagnostic_event);
                }
            }
            os_log_info(mm_log(),
                "Thermal inventory IOHID Product='%{public}s' temp=%{public}s%{public}.2f C",
                product[0] ? product : "(empty)",
                diagnostic_has_temp ? "" : "unavailable ",
                diagnostic_has_temp ? diagnostic_temp : 0.0);

            if (strcasestr(product, "tcal") || strcasestr(product, "tdev")) continue;

            MMSensorCandidate cand;
            strncpy(cand.name, product, sizeof(cand.name) - 1);
            cand.name[sizeof(cand.name) - 1] = '\0';
            cand.service = svc;

            if (strcasestr(product, "gdie") || strcasestr(product, "gpu")) {
                gpu_list[gpu_n++] = cand;
            }
            if (strcasestr(product, "tdie")) {
                die_list[die_n++] = cand;
            } else if (strcasestr(product, "pacc mtr") || strcasestr(product, "eacc mtr") || strcasestr(product, "soc mtr")) {
                mtr_list[mtr_n++] = cand;
            } else if (!strcasestr(product, "battery") && !strcasestr(product, "gas gauge") &&
                       !strcasestr(product, "nand") && !strcasestr(product, "charger") &&
                       !strcasestr(product, "wireless") && !strcasestr(product, "airport")) {
                filt_list[filt_n++] = cand;
            }
        }

        MMSensorCandidate *chosen = NULL;
        int chosen_n = 0;
        if (die_n > 0)       { chosen = die_list;  chosen_n = die_n; }
        else if (mtr_n > 0)  { chosen = mtr_list;  chosen_n = mtr_n; }
        else if (filt_n > 0) { chosen = filt_list; chosen_n = filt_n; }

        if (chosen && chosen_n > 0) {
            qsort(chosen, (size_t)chosen_n, sizeof(MMSensorCandidate), mm_sensor_cmp);
            int cap = (chosen_n > MM_MAX_TEMP_SVCS) ? MM_MAX_TEMP_SVCS : chosen_n;
            for (int i = 0; i < cap; i++) {
                int idx = (cap < chosen_n) ? (i * chosen_n) / cap : i;
                m->temp_services[i] = CFRetain(chosen[idx].service);
            }
            m->temp_service_count = cap;
        }
        if (gpu_n > 0) {
            qsort(gpu_list, (size_t)gpu_n, sizeof(MMSensorCandidate), mm_sensor_cmp);
            int cap = (gpu_n > MM_MAX_TEMP_SVCS) ? MM_MAX_TEMP_SVCS : gpu_n;
            for (int i = 0; i < cap; i++) {
                int idx = (cap < gpu_n) ? (i * gpu_n) / cap : i;
                m->gpu_temp_services[i] = CFRetain(gpu_list[idx].service);
            }
            m->gpu_temp_service_count = cap;
        }
    }

    free(die_list);
    free(mtr_list);
    free(filt_list);
    free(gpu_list);
    CFRelease(services);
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

static bool mm_read_disk_io_totals(uint64_t *out_read, uint64_t *out_write);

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
    m->snap.memoryPressure = MMMemoryPressureNormal;
    strncpy(m->snap.netInterface, "-", sizeof(m->snap.netInterface) - 1);
    strncpy(m->snap.netIPAddress, "-", sizeof(m->snap.netIPAddress) - 1);
    strncpy(m->snap.wifiInterface, "en0", sizeof(m->snap.wifiInterface) - 1);
    strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
    strncpy(m->snap.diskName, "Macintosh HD", sizeof(m->snap.diskName) - 1);

    vm_size_t ps = 0;
    m->vm_page_size = (host_page_size(m->host_port, &ps) == KERN_SUCCESS && ps > 0) ? (double)ps : 16384.0;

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
    m->last_gpu_retry_uptime = mm_uptime_seconds();

    // gpuAvailable is set by mm_update_gpu once utilization is read.
    m->gpu_service = mm_find_best_gpu_service();

    mm_setup_hid_temp_client(m);
    mm_setup_smc_fan(m);
    mm_setup_ioreport(m);
    if (mm_read_disk_io_totals(&m->disk_session_base_read, &m->disk_session_base_write)) {
        m->has_disk_session_base = true;
    }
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
    for (int i = 0; i < m->temp_service_count; i++) {
        if (m->temp_services[i]) CFRelease(m->temp_services[i]);
    }
    for (int i = 0; i < m->gpu_temp_service_count; i++) {
        if (m->gpu_temp_services[i]) CFRelease(m->gpu_temp_services[i]);
    }
    if (m->hid_client) CFRelease(m->hid_client);
    if (m->ioreport_prev_sample) CFRelease(m->ioreport_prev_sample);
    if (m->ioreport_subbed_channels) CFRelease(m->ioreport_subbed_channels);
    if (m->ioreport_subscription) CFRelease((CFTypeRef)m->ioreport_subscription);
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
    m->power_history_source = 0;
    m->snap.diskIOHistoryCount = 0;
}

bool mm_monitor_needs_net_warmup(const MMSystemMonitor *m) {
    if (!m) return false;
    double now = mm_uptime_seconds();
    return !m->has_prev_net || m->last_net_uptime <= 0.0 || (now - m->last_net_uptime) > 6.0;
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
    m->last_cpu_uptime = -1000.0;
    m->last_net_uptime = 0.0;
    m->last_disk_io_uptime = 0.0;
    m->has_prev_disk_io = false;
    m->last_proc_mach_time = 0;
    m->last_proc_uptime = 0.0;
    m->last_temp_uptime = -1000.0;
    m->last_power_uptime = -1000.0;
    if (m->ioreport_prev_sample) {
        CFRelease(m->ioreport_prev_sample);
        m->ioreport_prev_sample = NULL;
    }
    m->ioreport_prev_uptime = 0.0;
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
    if (iface_name && iface_name[0] != '\0') {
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

static void mm_smc_log_temperature_samples(MMSystemMonitor *m);

static void mm_update_temperature(MMSystemMonitor *m) {
    mm_smc_log_temperature_samples(m);
    if (m->temp_service_count <= 0 || !m->hid_copy_event || !m->hid_get_float_value) {
        m->snap.hasCpuTemp = false;
        return;
    }
    const int64_t kHIDEventTypeTemperature = 15;
    const uint32_t kHIDTemperatureField = (15u << 16);

    double sum = 0.0;
    int valid = 0;
    for (int i = 0; i < m->temp_service_count; i++) {
        CFTypeRef event = m->hid_copy_event(m->temp_services[i], kHIDEventTypeTemperature, 0, 0);
        if (!event) continue;
        double temp = m->hid_get_float_value(event, kHIDTemperatureField);
        CFRelease(event);
        if (temp > 10.0 && temp < 130.0) {
            sum += temp;
            valid++;
        }
    }
    if (valid > 0) {
        m->snap.hasCpuTemp = true;
        m->snap.cpuTempC = sum / (double)valid;
    } else {
        m->snap.hasCpuTemp = false;
    }

    double gsum = 0.0;
    int gvalid = 0;
    for (int i = 0; i < m->gpu_temp_service_count; i++) {
        CFTypeRef event = m->hid_copy_event(m->gpu_temp_services[i], kHIDEventTypeTemperature, 0, 0);
        if (!event) continue;
        double temp = m->hid_get_float_value(event, kHIDTemperatureField);
        CFRelease(event);
        if (temp > 10.0 && temp < 130.0) {
            gsum += temp;
            gvalid++;
        }
    }
    if (gvalid > 0) {
        m->snap.hasGpuTemp = true;
        m->snap.gpuTempC = gsum / (double)gvalid;
    } else {
        m->snap.hasGpuTemp = false;
    }
    mm_log_availability(&m->logged_temp_ok, m->snap.hasCpuTemp, "SoC temperature");
}


// MARK: - AppleSMC Fan Speed (Mac mini / Macs with fans)

static uint32_t mm_smc_fourcc(const char s[4]) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |
           ((uint32_t)(uint8_t)s[3]);
}

static bool mm_smc_read_key(io_connect_t conn, const char key_str[4], MMSMCKeyData *out_data) {
    if (conn == 0 || !out_data) return false;
    MMSMCKeyData in;
    memset(&in, 0, sizeof(in));
    in.key = mm_smc_fourcc(key_str);
    in.data8 = 9; // kSMCGetKeyInfo
    size_t out_sz = sizeof(*out_data);
    memset(out_data, 0, sizeof(*out_data));
    if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), out_data, &out_sz) != KERN_SUCCESS ||
        out_data->result != 0 || out_data->keyInfo.dataSize == 0 || out_data->keyInfo.dataSize > 32) {
        return false;
    }

    in.keyInfo.dataSize = out_data->keyInfo.dataSize;
    in.data8 = 5; // kSMCReadKey
    out_sz = sizeof(*out_data);
    uint32_t data_type = out_data->keyInfo.dataType;
    uint32_t data_size = out_data->keyInfo.dataSize;
    if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), out_data, &out_sz) != KERN_SUCCESS ||
        out_data->result != 0) {
        return false;
    }
    out_data->keyInfo.dataType = data_type;
    out_data->keyInfo.dataSize = data_size;
    return true;
}

static bool mm_smc_key_from_index(io_connect_t conn, uint32_t index, char out_key[5]) {
    if (conn == 0 || !out_key) return false;
    MMSMCKeyData in;
    MMSMCKeyData out;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.data8 = 8; // kSMCGetKeyFromIndex
    in.data32 = index;
    size_t out_sz = sizeof(out);
    if (IOConnectCallStructMethod(conn, 2, &in, sizeof(in), &out, &out_sz) != KERN_SUCCESS ||
        out.result != 0) {
        return false;
    }
    uint32_t key = out.key;
    out_key[0] = (char)((key >> 24) & 0xff);
    out_key[1] = (char)((key >> 16) & 0xff);
    out_key[2] = (char)((key >> 8) & 0xff);
    out_key[3] = (char)(key & 0xff);
    out_key[4] = '\0';
    for (int i = 0; i < 4; i++) {
        if (out_key[i] < 0x20 || out_key[i] > 0x7e) return false;
    }
    return true;
}

static bool mm_smc_read_temperature(io_connect_t conn, const char key[4], double *out_c) {
    MMSMCKeyData data;
    if (!mm_smc_read_key(conn, key, &data)) return false;
    uint32_t type = data.keyInfo.dataType;
    double value = 0.0;
    if (type == mm_smc_fourcc("flt ") && data.keyInfo.dataSize == 4) {
        float f = 0.0f;
        memcpy(&f, data.bytes, sizeof(f));
        value = (double)f;
    } else if (type == mm_smc_fourcc("sp78") && data.keyInfo.dataSize == 2) {
        int16_t raw = (int16_t)(((uint16_t)data.bytes[0] << 8) | (uint16_t)data.bytes[1]);
        value = (double)raw / 256.0;
    } else {
        return false;
    }
    if (!isfinite(value) || value < 10.0 || value > 130.0) return false;
    *out_c = value;
    return true;
}

static void mm_smc_log_temperature_samples(MMSystemMonitor *m) {
    if (!m || m->smc_conn == 0 || m->smc_temp_diag_key_count <= 0) return;
    double now = mm_uptime_seconds();
    if (m->last_smc_temp_diag_uptime > 0.0 &&
        (now - m->last_smc_temp_diag_uptime) < 10.0) return;
    m->last_smc_temp_diag_uptime = now;

    for (int i = 0; i < m->smc_temp_diag_key_count; i++) {
        double value = 0.0;
        const char *key = m->smc_temp_diag_keys[i];
        if (mm_smc_read_temperature(m->smc_conn, key, &value)) {
            os_log_info(mm_log(),
                "Thermal sample AppleSMC key=%{public}s value=%{public}.2f C",
                key, value);
        } else {
            os_log_info(mm_log(),
                "Thermal sample AppleSMC key=%{public}s unavailable", key);
        }
    }
}

static void mm_smc_log_temperature_inventory(MMSystemMonitor *m, io_connect_t conn) {
    MMSMCKeyData count_data;
    if (!mm_smc_read_key(conn, "#KEY", &count_data) ||
        count_data.keyInfo.dataType != mm_smc_fourcc("ui32") ||
        count_data.keyInfo.dataSize != 4) {
        os_log_info(mm_log(), "Thermal inventory AppleSMC key count unavailable");
        return;
    }
    uint32_t count = ((uint32_t)count_data.bytes[0] << 24) |
                     ((uint32_t)count_data.bytes[1] << 16) |
                     ((uint32_t)count_data.bytes[2] << 8) |
                     (uint32_t)count_data.bytes[3];
    if (count == 0 || count > 4096) {
        os_log_info(mm_log(), "Thermal inventory AppleSMC key count rejected: %{public}u", count);
        return;
    }

    uint32_t candidates = 0;
    uint32_t read_failures = 0;
    for (uint32_t i = 0; i < count; i++) {
        char key[5];
        if (!mm_smc_key_from_index(conn, i, key)) continue;
        MMSMCKeyData info;
        if (!mm_smc_read_key(conn, key, &info)) continue;
        uint32_t type = info.keyInfo.dataType;
        uint32_t size = info.keyInfo.dataSize;
        if (!((type == mm_smc_fourcc("flt ") && size == 4) ||
              (type == mm_smc_fourcc("sp78") && size == 2))) continue;

        double temperature = 0.0;
        if (mm_smc_read_temperature(conn, key, &temperature)) {
            os_log_info(mm_log(),
                "Thermal inventory AppleSMC temperature-range candidate key=%{public}s type=0x%{public}08x size=%{public}u value=%{public}.2f C",
                key, type, size, temperature);
            candidates++;
            bool diagnostic_family =
                (key[0] == 'T' && (key[1] == 'p' || key[1] == 'e' || key[1] == 'g')) ||
                (memcmp(key, "TCM", 3) == 0);
            if (diagnostic_family && m->smc_temp_diag_key_count < MM_MAX_SMC_TEMP_DIAG_KEYS) {
                int slot = m->smc_temp_diag_key_count++;
                memcpy(m->smc_temp_diag_keys[slot], key, 5);
            }
        } else {
            read_failures++;
        }
    }
    os_log_info(mm_log(),
        "Thermal inventory AppleSMC enumeration complete: key_count=%{public}u temperature_range_candidates=%{public}u invalid_or_unreadable=%{public}u",
        count, candidates, read_failures);
}

static bool mm_smc_read_float(io_connect_t conn, const char key_str[4], double *out_val) {
    MMSMCKeyData data;
    if (!mm_smc_read_key(conn, key_str, &data)) return false;
    uint32_t dt = data.keyInfo.dataType;
    if (dt == mm_smc_fourcc("flt ") && data.keyInfo.dataSize == 4) {
        float f = 0.0f;
        memcpy(&f, data.bytes, 4);
        if (!isfinite(f)) return false;
        *out_val = (double)f;
        return true;
    }
    if (dt == mm_smc_fourcc("fpe2") && data.keyInfo.dataSize == 2) {
        uint16_t raw = ((uint16_t)data.bytes[0] << 8) | (uint16_t)data.bytes[1];
        *out_val = (double)raw / 4.0;
        return true;
    }
    if (dt == mm_smc_fourcc("ui8 ") && data.keyInfo.dataSize >= 1) {
        *out_val = (double)data.bytes[0];
        return true;
    }
    return false;
}

static void mm_setup_smc_fan(MMSystemMonitor *m) {
    io_service_t svc = IOServiceGetMatchingService(MM_IO_MAIN_PORT, IOServiceMatching("AppleSMC"));
    if (svc == 0) {
        os_log_info(mm_log(), "AppleSMC service unavailable; fan speed disabled");
        return;
    }
    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self_, 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || conn == 0) {
        os_log_info(mm_log(), "AppleSMC open failed (%d); fan speed disabled", kr);
        return;
    }
    double fnum = 0.0;
    if (!mm_smc_read_float(conn, "FNum", &fnum) || fnum < 1.0) {
        IOServiceClose(conn);
        return;
    }
    m->smc_conn = conn;
    os_log_info(mm_log(),
        "Thermal inventory AppleSMC connection available; fan_count=%{public}d.",
        (int)fnum);
    mm_smc_log_temperature_inventory(m, conn);
    int count = (int)fnum;
    if (count > 10) count = 10;
    m->smc_fan_count = count;
    for (int i = 0; i < count; i++) {
        char key[5] = { 'F', (char)('0' + i), 'M', 'x', '\0' };
        double max_rpm = 0.0;
        if (mm_smc_read_float(conn, key, &max_rpm) && max_rpm > 0.0 && max_rpm < 20000.0) {
            m->smc_fan_max_rpm[i] = max_rpm;
        }
    }
    if (count > 0) m->snap.fanMaxRPM = m->smc_fan_max_rpm[0];
}

static void mm_update_fan(MMSystemMonitor *m) {
    if (m->smc_conn == 0 || m->smc_fan_count <= 0) {
        m->snap.hasFan = false;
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
    } else {
        m->snap.hasFan = false;
        m->snap.fanRPM = 0.0;
    }
    mm_log_availability(&m->logged_fan_ok, m->snap.hasFan, "Fan speed");
}

// MARK: - IOReport SoC power (desktop)

static void mm_setup_ioreport(MMSystemMonitor *m) {
    void *lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) {
        const char *err = dlerror();
        os_log_info(mm_log(), "libIOReport.dylib unavailable; SoC power disabled: %{public}s",
                    err ? err : "unknown");
        return;
    }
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
    m->ioreport_simple_value =
        (MMIOReportSimpleGetIntegerValueFunc)dlsym(lib, "IOReportSimpleGetIntegerValue");
    if (!copy_channels || !create_subscription || !m->ioreport_create_samples ||
        !m->ioreport_create_samples_delta || !m->ioreport_channel_name ||
        !m->ioreport_simple_value) {
        os_log_info(mm_log(), "IOReport symbols missing; SoC power disabled");
        return;
    }
    CFDictionaryRef channels = copy_channels(CFSTR("Energy Model"), NULL, 0, 0, 0);
    if (!channels) {
        os_log_info(mm_log(), "IOReport Energy Model group unavailable");
        return;
    }
    CFMutableDictionaryRef desired =
        CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, channels);
    CFRelease(channels);
    if (!desired) return;
    CFMutableDictionaryRef subbed = NULL;
    void *subscription = create_subscription(NULL, desired, &subbed, 0, NULL);
    CFRelease(desired);
    if (!subscription || !subbed) {
        if (subbed) CFRelease(subbed);
        if (subscription) CFRelease((CFTypeRef)subscription);
        os_log_info(mm_log(), "IOReportCreateSubscription failed");
        return;
    }
    m->ioreport_subscription = subscription;
    m->ioreport_subbed_channels = subbed;
    // Prime the baseline so the first power update has a delta.
    m->ioreport_prev_sample = m->ioreport_create_samples(subscription, subbed, NULL);
    m->ioreport_prev_uptime = mm_uptime_seconds();
}

static void mm_update_ioreport_power(MMSystemMonitor *m) {
    if (!m->ioreport_subscription || !m->ioreport_subbed_channels) {
        m->snap.hasSystemPower = false;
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
        m->snap.hasSystemPower = false;
        return;
    }
    if (!m->ioreport_prev_sample) {
        m->ioreport_prev_sample = sample;
        m->ioreport_prev_uptime = now;
        return;
    }
    double elapsed = now - m->ioreport_prev_uptime;
    if (elapsed < 0.5 || elapsed > 60.0) {
        CFRelease(m->ioreport_prev_sample);
        m->ioreport_prev_sample = sample;
        m->ioreport_prev_uptime = now;
        return;
    }
    CFDictionaryRef delta =
        m->ioreport_create_samples_delta(m->ioreport_prev_sample, sample, NULL);
    CFRelease(m->ioreport_prev_sample);
    m->ioreport_prev_sample = sample;
    m->ioreport_prev_uptime = now;
    if (!delta) {
        m->snap.hasSystemPower = false;
        return;
    }

    double cpu_j = 0.0, gpu_j = 0.0, ane_j = 0.0, dram_j = 0.0;
    bool saw_gpu_energy = false;
    double gpu_fallback_j = 0.0;
    CFArrayRef items = (CFArrayRef)CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
    if (items && CFGetTypeID(items) == CFArrayGetTypeID()) {
        CFIndex count = CFArrayGetCount(items);
        for (CFIndex i = 0; i < count; i++) {
            CFDictionaryRef channel = (CFDictionaryRef)CFArrayGetValueAtIndex(items, i);
            if (!channel || CFGetTypeID(channel) != CFDictionaryGetTypeID()) continue;
            CFStringRef name_ref = m->ioreport_channel_name(channel);
            if (!name_ref) continue;
            char name[128];
            if (!CFStringGetCString(name_ref, name, sizeof(name), kCFStringEncodingUTF8)) continue;

            int kind = mm_ioreport_channel_kind(name);
            if (kind == 0) continue;

            double scale = 1e-3;
            if (m->ioreport_channel_unit) {
                CFStringRef unit_ref = m->ioreport_channel_unit(channel);
                char unit[32] = "";
                if (unit_ref && CFStringGetCString(unit_ref, unit, sizeof(unit), kCFStringEncodingUTF8)) {
                    size_t ulen = strlen(unit);
                    while (ulen > 0 && isspace((unsigned char)unit[ulen - 1])) unit[--ulen] = '\0';
                }
                scale = mm_energy_unit_scale(unit);
            }
            double joules = (double)m->ioreport_simple_value(channel, 0) * scale;
            if (joules < 0.0) joules = 0.0;
            switch (kind) {
                case 1: cpu_j += joules; break;
                case 2: gpu_j += joules; saw_gpu_energy = true; break;
                case 3: ane_j += joules; break;
                case 4: dram_j += joules; break;
                case 5: gpu_fallback_j += joules; break;
            }
        }
    }
    CFRelease(delta);
    if (!saw_gpu_energy) gpu_j = gpu_fallback_j;

    double total_w = (cpu_j + gpu_j + ane_j + dram_j) / elapsed;
    if (total_w <= 0.01) {
        // Channels present but not updating (seen for unprivileged readers
        // on some macOS versions): report unavailable rather than 0.0W.
        m->snap.hasSystemPower = false;
        m->snap.systemPowerW = 0.0;
        m->snap.cpuPowerW = m->snap.gpuPowerW = 0.0;
        m->snap.anePowerW = m->snap.dramPowerW = 0.0;
        return;
    }
    m->snap.hasSystemPower = true;
    m->snap.systemPowerW = total_w;
    m->snap.cpuPowerW = cpu_j / elapsed;
    m->snap.gpuPowerW = gpu_j / elapsed;
    m->snap.anePowerW = ane_j / elapsed;
    m->snap.dramPowerW = dram_j / elapsed;
}

static void mm_update_power(MMSystemMonitor *m) {
    mm_update_ioreport_power(m);
    if (m->smc_conn != 0) {
        double pstr = 0.0;
        if (mm_smc_read_float(m->smc_conn, "PSTR", &pstr) && pstr > 0.0 && pstr < 500.0) {
            m->snap.hasSmcSystemPower = true;
            m->snap.smcSystemPowerW = pstr;
        } else {
            m->snap.hasSmcSystemPower = false;
            m->snap.smcSystemPowerW = 0.0;
        }
        double pdtr = 0.0;
        if (mm_smc_read_float(m->smc_conn, "PDTR", &pdtr) && pdtr > 0.0 && pdtr < 500.0) {
            m->snap.hasAdapterPower = true;
            m->snap.adapterPowerW = pdtr;
        } else {
            m->snap.hasAdapterPower = false;
            m->snap.adapterPowerW = 0.0;
        }
    }
    mm_log_availability(&m->logged_power_ok, m->snap.hasSystemPower || m->snap.hasSmcSystemPower, "System power");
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
    if (!found && (m->gpu_service == 0) &&
        (m->last_gpu_retry_uptime <= 0.0 || now - m->last_gpu_retry_uptime >= 30.0)) {
        m->last_gpu_retry_uptime = now;
        m->gpu_service = mm_find_best_gpu_service();
        if (m->gpu_service != 0) {
            found = mm_read_gpu_usage(m->gpu_service, &usage);
            if (!found) {
                IOObjectRelease(m->gpu_service);
                m->gpu_service = 0;
            }
        }
    }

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
    // Avoid noisy readings on very short sampling windows (< 0.4s)
    if (m->prev_cpu_info && (now_uptime - m->last_cpu_uptime) < 0.4) {
        if (push_history) {
            mm_history_push(m->snap.cpuHistory, &m->snap.cpuHistoryCount,
                            m->snap.cpuAvailable ? m->snap.cpuUsage : NAN);
        }
        return;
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

        int core_cap = safe_count < MM_MAX_CORES ? safe_count : MM_MAX_CORES;
        m->snap.cpuCoreCount = core_cap;
        for (int i = 0; i < safe_count; i++) {
            int off = CPU_STATE_MAX * i;
            double user = (double)((uint32_t)info[off + CPU_STATE_USER]   - (uint32_t)m->prev_cpu_info[off + CPU_STATE_USER]);
            double sys  = (double)((uint32_t)info[off + CPU_STATE_SYSTEM] - (uint32_t)m->prev_cpu_info[off + CPU_STATE_SYSTEM]);
            double nice = (double)((uint32_t)info[off + CPU_STATE_NICE]   - (uint32_t)m->prev_cpu_info[off + CPU_STATE_NICE]);
            double idle = (double)((uint32_t)info[off + CPU_STATE_IDLE]   - (uint32_t)m->prev_cpu_info[off + CPU_STATE_IDLE]);
            total_user += user + nice;
            total_sys  += sys;
            total_all  += user + sys + nice + idle;
            if (i < core_cap) {
                double core_all = user + sys + nice + idle;
                m->snap.cpuCorePercent[i] = (core_all > 0.0)
                    ? mm_clamp(((user + nice + sys) / core_all) * 100.0, 0.0, 100.0)
                    : 0.0;
            }
        }
        vm_size_t prev_sz = (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t);
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info, prev_sz);
    }

    m->prev_cpu_info = info;
    m->prev_cpu_info_count = num_info;

    m->snap.cpuAvailable = (total_all > 0.0);
    if (m->snap.cpuAvailable) {
        m->snap.cpuUsage = mm_clamp(((total_user + total_sys) / total_all) * 100.0, 0.0, 100.0);
    }
    if (push_history) {
        mm_history_push(m->snap.cpuHistory, &m->snap.cpuHistoryCount,
                        m->snap.cpuAvailable ? m->snap.cpuUsage : NAN);
    }
}

// MARK: - Memory

static void mm_update_memory(MMSystemMonitor *m, bool push_history) {
    vm_statistics64_data_t stats;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(m->host_port, HOST_VM_INFO64, (host_info64_t)&stats, &count) != KERN_SUCCESS) {
        m->snap.memoryAvailable = false;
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
    if (total_bytes > 0.0 && used_bytes > total_bytes) used_bytes = total_bytes;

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

    int32_t pressure_raw = 1;
    size_t pressure_sz = sizeof(pressure_raw);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure_raw, &pressure_sz, NULL, 0) == 0) {
        if (pressure_raw == MMMemoryPressureCritical)      m->snap.memoryPressure = MMMemoryPressureCritical;
        else if (pressure_raw == MMMemoryPressureWarning)  m->snap.memoryPressure = MMMemoryPressureWarning;
        else                                               m->snap.memoryPressure = MMMemoryPressureNormal;
    }

    if (push_history) {
        mm_history_push(m->snap.memHistory, &m->snap.memHistoryCount,
                        m->snap.memoryAvailable ? m->snap.memoryPercent : NAN);
    }
}

// MARK: - Disk, live I/O & NVMe SMART

static void mm_update_disk(MMSystemMonitor *m) {
    m->snap.diskAvailable = false;
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, CFSTR("/"), kCFURLPOSIXPathStyle, true);
    if (!url) return;

    CFTypeRef name_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeNameKey, &name_ref, NULL) && name_ref) {
        if (CFGetTypeID(name_ref) == CFStringGetTypeID()) {
            CFStringGetCString((CFStringRef)name_ref, m->snap.diskName,
                               (CFIndex)sizeof(m->snap.diskName), kCFStringEncodingUTF8);
        }
        CFRelease(name_ref);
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
    if (!ok_total || !ok_avail || total_val <= 0) return;

    int64_t used_val = total_val - avail_val;
    if (used_val < 0) used_val = 0;

    m->snap.diskTotalGB = (double)total_val / 1e9;
    m->snap.diskUsedGB  = (double)used_val / 1e9;
    m->snap.diskFreeGB  = m->snap.diskTotalGB - m->snap.diskUsedGB;
    if (m->snap.diskFreeGB < 0.0) m->snap.diskFreeGB = 0.0;
    m->snap.diskPurgeableGB = (ok_imp && ok_reg && imp_val > reg_val)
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
        entry, kIOServicePlane, CFSTR("Protocol Characteristics"),
        kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
    if (proto) {
        bool is_virtual = false;
        if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
            CFTypeRef interconnect = CFDictionaryGetValue((CFDictionaryRef)proto, CFSTR("Physical Interconnect"));
            if (interconnect && CFGetTypeID(interconnect) == CFStringGetTypeID()) {
                is_virtual = (CFStringCompare((CFStringRef)interconnect, CFSTR("Virtual Interface"), 0) == kCFCompareEqualTo);
            }
        }
        CFRelease(proto);
        if (is_virtual) return true;
    }
    return false;
}

static bool mm_read_disk_io_totals(uint64_t *out_read, uint64_t *out_write) {
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, IOServiceMatching("IOBlockStorageDriver"), &iter) != KERN_SUCCESS) {
        return false;
    }
    uint64_t total_read = 0, total_write = 0;
    io_registry_entry_t entry = 0;
    while ((entry = IOIteratorNext(iter)) != 0) {
        if (!mm_is_virtual_disk_driver(entry)) {
            CFTypeRef stats_ref = IORegistryEntryCreateCFProperty(entry, CFSTR(kIOBlockStorageDriverStatisticsKey),
                                                                  kCFAllocatorDefault, 0);
            if (stats_ref) {
                if (CFGetTypeID(stats_ref) == CFDictionaryGetTypeID()) {
                    CFDictionaryRef dict = (CFDictionaryRef)stats_ref;
                    int64_t r = 0, w = 0;
                    if (mm_cfnumber_to_int64(CFDictionaryGetValue(dict, CFSTR(kIOBlockStorageDriverStatisticsBytesReadKey)), &r) && r > 0) {
                        total_read += (uint64_t)r;
                    }
                    if (mm_cfnumber_to_int64(CFDictionaryGetValue(dict, CFSTR(kIOBlockStorageDriverStatisticsBytesWrittenKey)), &w) && w > 0) {
                        total_write += (uint64_t)w;
                    }
                }
                CFRelease(stats_ref);
            }
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(iter);
    if (out_read) *out_read = total_read;
    if (out_write) *out_write = total_write;
    return true;
}

static void mm_update_disk_io(MMSystemMonitor *m, double now_uptime) {
    uint64_t total_read = 0, total_write = 0;
    if (!mm_read_disk_io_totals(&total_read, &total_write)) {
        m->snap.diskIOAvailable = false;
        m->snap.diskReadBps = m->snap.diskWriteBps = 0.0;
        int c_r = m->snap.diskIOHistoryCount;
        int c_w = m->snap.diskIOHistoryCount;
        mm_history_push(m->snap.diskReadHistory, &c_r, NAN);
        mm_history_push(m->snap.diskWriteHistory, &c_w, NAN);
        m->snap.diskIOHistoryCount = c_r;
        return;
    }
    m->snap.diskIOAvailable = true;

    if (!m->has_disk_session_base) {
        m->disk_session_base_read = total_read;
        m->disk_session_base_write = total_write;
        m->has_disk_session_base = true;
    }
    // True session total since launch (current - launch baseline), accurate even
    // across long gaps when the Disk detail page was closed.
    m->snap.diskSessionReadBytes = (total_read >= m->disk_session_base_read)
        ? (total_read - m->disk_session_base_read) : 0;
    m->snap.diskSessionWriteBytes = (total_write >= m->disk_session_base_write)
        ? (total_write - m->disk_session_base_write) : 0;

    double elapsed = (m->last_disk_io_uptime > 0.0) ? (now_uptime - m->last_disk_io_uptime) : 0.0;
    if (m->has_prev_disk_io && elapsed >= 0.1 && elapsed <= 15.0) {
        uint64_t dr = (total_read >= m->disk_prev_read) ? (total_read - m->disk_prev_read) : 0;
        uint64_t dw = (total_write >= m->disk_prev_write) ? (total_write - m->disk_prev_write) : 0;
        m->snap.diskReadBps = (double)dr / elapsed;
        m->snap.diskWriteBps = (double)dw / elapsed;
    } else {
        m->snap.diskReadBps = 0.0;
        m->snap.diskWriteBps = 0.0;
    }
    m->disk_prev_read = total_read;
    m->disk_prev_write = total_write;
    m->has_prev_disk_io = true;
    m->last_disk_io_uptime = now_uptime;

    int c_r = m->snap.diskIOHistoryCount;
    int c_w = m->snap.diskIOHistoryCount;
    mm_history_push(m->snap.diskReadHistory, &c_r, m->snap.diskReadBps);
    mm_history_push(m->snap.diskWriteHistory, &c_w, m->snap.diskWriteBps);
    m->snap.diskIOHistoryCount = c_r;
}

static bool mm_try_read_nvme_smart_matching(MMSystemMonitor *m, CFMutableDictionaryRef matching) {
    if (!matching) return false;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, matching, &iter) != KERN_SUCCESS) {
        return false;
    }

    bool got_smart = false;
    io_service_t svc = 0;
    while (!got_smart && (svc = IOIteratorNext(iter)) != 0) {
        IOCFPlugInInterface **plug = NULL;
        SInt32 score = 0;
        kern_return_t kr = IOCreatePlugInInterfaceForService(
            svc, MM_NVME_SMART_USER_CLIENT_TYPE_ID, kIOCFPlugInInterfaceID, &plug, &score);
        if (kr == KERN_SUCCESS && plug) {
            MMIONVMeSMARTInterface **smart_iface = NULL;
            HRESULT hr = (*plug)->QueryInterface(
                plug, CFUUIDGetUUIDBytes(MM_NVME_SMART_INTERFACE_ID), (LPVOID *)&smart_iface);
            if (hr == S_OK && smart_iface) {
                MMNVMeSMARTData raw;
                memset(&raw, 0, sizeof(raw));
                IOReturn sr = (*smart_iface)->SMARTReadData(smart_iface, &raw);
                if (sr == kIOReturnSuccess) {
                    m->snap.hasSmart = true;
                    m->snap.smartVerified = (raw.CRITICAL_WARNING == 0);
                    m->snap.smartTotalReadTB = mm_nvme_data_units_to_tb(raw.DATA_UNITS_READ[0], raw.DATA_UNITS_READ[1]);
                    m->snap.smartTotalWrittenTB = mm_nvme_data_units_to_tb(raw.DATA_UNITS_WRITTEN[0], raw.DATA_UNITS_WRITTEN[1]);
                    int temp_k = (int)raw.TEMPERATURE;
                    m->snap.smartTempC = (temp_k > 200 && temp_k < 450) ? (temp_k - 273) : 0;
                    int used = (int)raw.PERCENTAGE_USED;
                    m->snap.smartHealthPercent = (int)mm_clamp((double)(100 - used), 0.0, 100.0);
                    m->snap.smartPowerCycles = raw.POWER_CYCLES[0];
                    m->snap.smartPowerOnHours = raw.POWER_ON_HOURS[0];
                    got_smart = true;
                } else {
                    os_log_info(mm_log(), "NVMe SMARTReadData failed: 0x%x", sr);
                }
                (*smart_iface)->Release(smart_iface);
            }
            IODestroyPlugInInterface(plug);
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return got_smart;
}

static void mm_update_disk_smart(MMSystemMonitor *m) {
    m->snap.hasSmart = false;
    // Apple Silicon (M1-M4) exposes "NVMe SMART Capable" on IONVMeBlockStorageDevice
    // under AppleANS3NVMeController rather than generic IONVMeController.
    CFMutableDictionaryRef prop_match = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef matching = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    bool ok = false;
    if (prop_match && matching) {
        CFDictionarySetValue(prop_match, CFSTR("NVMe SMART Capable"), kCFBooleanTrue);
        CFDictionarySetValue(matching, CFSTR(kIOPropertyMatchKey), prop_match);
        CFRelease(prop_match);
        ok = mm_try_read_nvme_smart_matching(m, matching);
    } else {
        if (prop_match) CFRelease(prop_match);
        if (matching) CFRelease(matching);
    }
    if (!ok) ok = mm_try_read_nvme_smart_matching(m, IOServiceMatching("IONVMeBlockStorageDevice"));
    if (!ok) ok = mm_try_read_nvme_smart_matching(m, IOServiceMatching("AppleANS3NVMeController"));
    if (!ok) {
        m->snap.hasSmart = false;
        os_log_info(mm_log(), "NVMe SMART data unavailable");
    }
}

// MARK: - Network

// Interface classification from SCNetworkInterfaceGetInterfaceType, used
// internally to find the Ethernet interface; not part of the snapshot.
typedef enum {
    MMNetInterfaceUnknown  = 0,
    MMNetInterfaceWiFi     = 1,
    MMNetInterfaceEthernet = 2,
    MMNetInterfaceCellular = 3,
    MMNetInterfaceOther    = 4,
} MMNetInterfaceType;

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
    // Created once and kept: this runs on the sampler queue only.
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

static MMNetInterfaceType mm_interface_type_for_bsd(const char *bsd_name,
                                                    const char *wifi_name) {
    if (!bsd_name || bsd_name[0] == '\0' || strcmp(bsd_name, "-") == 0) {
        return MMNetInterfaceUnknown;
    }
    // Sampler-queue-only cache: a BSD name's interface type is stable, so
    // the CopyAll walk only repeats for a name not seen before.
    static char cached_names[8][32];
    static MMNetInterfaceType cached_types[8];
    static int cached_next = 0;
    for (int i = 0; i < 8; i++) {
        if (cached_types[i] != MMNetInterfaceUnknown &&
            strcmp(cached_names[i], bsd_name) == 0) {
            return cached_types[i];
        }
    }
    MMNetInterfaceType result = MMNetInterfaceUnknown;
    CFArrayRef interfaces = SCNetworkInterfaceCopyAll();
    if (interfaces) {
        MMNetInterfaceType found = MMNetInterfaceUnknown;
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
                found = MMNetInterfaceWiFi;
            } else if (type && CFStringCompare(type, kSCNetworkInterfaceTypeEthernet, 0) == kCFCompareEqualTo) {
                found = MMNetInterfaceEthernet;
            } else if (type && CFStringCompare(type, kSCNetworkInterfaceTypeWWAN, 0) == kCFCompareEqualTo) {
                found = MMNetInterfaceCellular;
            } else {
                found = MMNetInterfaceOther;
            }
            break;
        }
        CFRelease(interfaces);
        result = found;
    }
    if (result == MMNetInterfaceUnknown) {
        // Fallback when SystemConfiguration has no entry (e.g. VPN-only):
        // the Wi-Fi interface name is known exactly from CoreWLAN.
        if (wifi_name && wifi_name[0] != '\0' && strcmp(bsd_name, wifi_name) == 0) {
            result = MMNetInterfaceWiFi;
        } else if (strncmp(bsd_name, "pdp_ip", 6) == 0) {
            result = MMNetInterfaceCellular;
        } else {
            result = MMNetInterfaceOther;
        }
    }
    strncpy(cached_names[cached_next], bsd_name, sizeof(cached_names[cached_next]) - 1);
    cached_names[cached_next][sizeof(cached_names[cached_next]) - 1] = '\0';
    cached_types[cached_next] = result;
    cached_next = (cached_next + 1) % 8;
    return result;
}

static void mm_refresh_network_ip(MMSystemMonitor *m, bool use_physical, double now_uptime) {
    m->last_ip_uptime = now_uptime;
    m->snap.networkIPAvailable = false;
    char primary_iface[32];
    mm_primary_interface_name(primary_iface, sizeof(primary_iface));
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) != 0 || !ifaddr) return;
    m->snap.networkIPAvailable = true;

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
            mm_interface_type_for_bsd(p->ifa_name, m->snap.wifiInterface) == MMNetInterfaceEthernet &&
            traffic >= best_eth_traffic) {
            best_eth_traffic = traffic;
            strncpy(best_eth_iface, p->ifa_name, sizeof(best_eth_iface) - 1);
            best_eth_iface[sizeof(best_eth_iface) - 1] = '\0';
            strncpy(best_eth_ip, host, sizeof(best_eth_ip) - 1);
            best_eth_ip[sizeof(best_eth_ip) - 1] = '\0';
        }
    }
    freeifaddrs(ifaddr);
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
static void mm_update_network(MMSystemMonitor *m,
                              bool refresh_ip,
                              bool push_history,
                              bool replace_last,
                              bool commit_baseline,
                              double now_uptime) {
    double elapsed = (m->last_net_uptime > 0.0) ? (now_uptime - m->last_net_uptime) : 0.0;
    m->snap.networkAvailable = false;
    // Baseline timestamp advances only after a successful sysctl below;
    // moving it first would inflate the next tick's rate after a failure.

    int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;

    if (!m->net_sysctl_buf) {
        if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || len == 0) goto finish_history;
        size_t cap = len * 2;
        if (cap < 16384) cap = 16384;
        m->net_sysctl_buf = (uint8_t *)malloc(cap);
        if (!m->net_sysctl_buf) goto finish_history;
        m->net_sysctl_cap = cap;
    }

    len = m->net_sysctl_cap;
    int rc = sysctl(mib, 6, m->net_sysctl_buf, &len, NULL, 0);
    if (rc != 0 && errno == ENOMEM) {
        size_t needed = 0;
        if (sysctl(mib, 6, NULL, &needed, NULL, 0) != 0 || needed == 0) goto finish_history;
        uint8_t *nb = (uint8_t *)realloc(m->net_sysctl_buf, needed * 2);
        if (!nb) goto finish_history;
        m->net_sysctl_buf = nb;
        m->net_sysctl_cap = needed * 2;
        len = m->net_sysctl_cap;
        rc = sysctl(mib, 6, m->net_sysctl_buf, &len, NULL, 0);
    }
    if (rc != 0 || len == 0) goto finish_history;
    m->snap.networkAvailable = true;
    if (commit_baseline) m->last_net_uptime = now_uptime;

    for (int i = 0; i < m->net_iface_count; i++) m->net_ifaces[i].seen_this_tick = false;

    const uint32_t req_flags = (uint32_t)(IFF_UP | IFF_RUNNING);
    const uint32_t lo_flag = (uint32_t)IFF_LOOPBACK;
    bool has_physical = false;

    size_t offset = 0;
    while (offset + sizeof(struct if_msghdr) <= len) {
        struct if_msghdr ifm;
        memcpy(&ifm, m->net_sysctl_buf + offset, sizeof(ifm));
        if (ifm.ifm_msglen == 0 || offset + ifm.ifm_msglen > len) break;

        if (ifm.ifm_type == RTM_IFINFO2 && offset + sizeof(struct if_msghdr2) <= len) {
            struct if_msghdr2 if2m;
            memcpy(&if2m, m->net_sysctl_buf + offset, sizeof(if2m));
            uint32_t flags = (uint32_t)if2m.ifm_flags;
            if ((flags & lo_flag) == 0 && (flags & req_flags) == req_flags) {
                MMNetIfaceEntry *e = mm_find_or_add_iface(m, if2m.ifm_index, now_uptime);
                if (e) {
                    e->seen_this_tick = true;
                    e->curr_in  = if2m.ifm_data.ifi_ibytes;
                    e->curr_out = if2m.ifm_data.ifi_obytes;
                    e->baudrate = if2m.ifm_data.ifi_baudrate;
                    if (e->is_physical) has_physical = true;
                }
            }
        }
        offset += ifm.ifm_msglen;
    }

    // Refresh interface classification/IP before matching per-interface deltas
    // so ethInterface and wifiInterface are current on the same tick.
    if (refresh_ip) {
        mm_refresh_network_ip(m, has_physical, now_uptime);
    }

    uint64_t delta_in = 0, delta_out = 0;
    uint64_t eth_delta_in = 0, eth_delta_out = 0;
    uint64_t wifi_delta_in = 0, wifi_delta_out = 0;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (!e->seen_this_tick) {
            if (commit_baseline) e->has_prev = false;
            continue;
        }
        if (has_physical && !e->is_physical) continue;

        uint64_t di = 0, do_ = 0;
        if (m->has_prev_net && e->has_prev) {
            if (e->curr_in >= e->prev_in)   di  = (e->curr_in  - e->prev_in);
            if (e->curr_out >= e->prev_out) do_ = (e->curr_out - e->prev_out);
            delta_in  += di;
            delta_out += do_;
            if (m->snap.ethConnected && strcmp(e->name, m->snap.ethInterface) == 0) {
                eth_delta_in += di;
                eth_delta_out += do_;
            }
            if (m->snap.wifiConnected && strcmp(e->name, m->snap.wifiInterface) == 0) {
                wifi_delta_in += di;
                wifi_delta_out += do_;
            }
        }
        if (commit_baseline) {
            e->prev_in = e->curr_in;
            e->prev_out = e->curr_out;
            e->has_prev = true;
        }
    }

    if (!m->has_prev_net) {
        if (commit_baseline) m->has_prev_net = true;
        m->snap.netInBps = 0.0;
        m->snap.netOutBps = 0.0;
        m->snap.ethInBps = 0.0;
        m->snap.ethOutBps = 0.0;
        m->snap.wifiInBps = 0.0;
        m->snap.wifiOutBps = 0.0;
    } else if (elapsed >= 0.1 && elapsed <= 15.0) {
        m->snap.netInBps  = (double)delta_in / elapsed;
        m->snap.netOutBps = (double)delta_out / elapsed;
        m->snap.ethInBps  = (double)eth_delta_in / elapsed;
        m->snap.ethOutBps = (double)eth_delta_out / elapsed;
        m->snap.wifiInBps  = (double)wifi_delta_in / elapsed;
        m->snap.wifiOutBps = (double)wifi_delta_out / elapsed;
        if (commit_baseline) {
            m->snap.netSessionInBytes  += delta_in;
            m->snap.netSessionOutBytes += delta_out;
        }
    } else {
        m->snap.netInBps = 0.0;
        m->snap.netOutBps = 0.0;
        m->snap.ethInBps = 0.0;
        m->snap.ethOutBps = 0.0;
        m->snap.wifiInBps = 0.0;
        m->snap.wifiOutBps = 0.0;
    }

finish_history:
    if (!m->snap.networkAvailable) {
        m->snap.netInBps = m->snap.netOutBps = 0.0;
    }
    if (push_history) {
        int c_in = m->snap.netHistoryCount;
        int c_out = m->snap.netHistoryCount;
        double in_sample = m->snap.networkAvailable ? m->snap.netInBps : NAN;
        double out_sample = m->snap.networkAvailable ? m->snap.netOutBps : NAN;
        mm_history_push(m->snap.netInHistory, &c_in, in_sample);
        mm_history_push(m->snap.netOutHistory, &c_out, out_sample);
        m->snap.netHistoryCount = c_in;
    } else if (replace_last && m->snap.netHistoryCount > 0) {
        int idx = m->snap.netHistoryCount - 1;
        m->snap.netInHistory[idx] = m->snap.networkAvailable ? m->snap.netInBps : NAN;
        m->snap.netOutHistory[idx] = m->snap.networkAvailable ? m->snap.netOutBps : NAN;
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

    int est_bytes = proc_listpids(list_type, list_arg, NULL, 0);
    if (est_bytes <= 0) {
        m->snap.processesAvailable = false;
        m->snap.topCPUCount = m->snap.topRAMCount = 0;
        return;
    }

    size_t needed = ((size_t)est_bytes / sizeof(pid_t)) * 2;
    if (needed < 64) needed = 64;
    if (m->pids_buf_cap < needed) {
        pid_t *nb = (pid_t *)realloc(m->pids_buf, needed * sizeof(pid_t));
        if (!nb) {
            m->snap.processesAvailable = false;
            m->snap.topCPUCount = m->snap.topRAMCount = 0;
            return;
        }
        m->pids_buf = nb;
        m->pids_buf_cap = needed;
    }

    int ret_bytes = proc_listpids(list_type, list_arg, m->pids_buf, (int)(m->pids_buf_cap * sizeof(pid_t)));
    if (ret_bytes <= 0) {
        m->snap.processesAvailable = false;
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
        if (found_prev && entry->start_abstime == start_abstime) {
            if (dt_mach > 0.0 && total_mach >= entry->total_mach_time) {
                cpu_pct = mm_clamp(((double)(total_mach - entry->total_mach_time) / dt_mach) * 100.0, 0.0, max_cpu_pct);
            }
        } else {
            if (!mm_fetch_proc_name(pid, entry->name, sizeof(entry->name))) {
                entry->gen = 0;
                continue;
            }
        }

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

    m->snap.topCPUCount = top_cpu_n;
    if (top_cpu_n > 0) memcpy(m->snap.topCPU, top_cpu, (size_t)top_cpu_n * sizeof(MMProcessItem));
    m->snap.topRAMCount = top_ram_n;
    if (top_ram_n > 0) memcpy(m->snap.topRAM, top_ram, (size_t)top_ram_n * sizeof(MMProcessItem));
}

static void mm_push_power_history(MMSystemMonitor *m) {
    // Lock the power chart to a single source (1 = SMC PSTR, 2 = IOReport SoC)
    // so a transient SMC read failure never jumps between whole-system and SoC
    // power or injects a synthetic 0 W point.
    if (m->power_history_source == 0) {
        if (m->snap.hasSmcSystemPower) {
            m->power_history_source = 1;
        } else if (m->snap.hasSystemPower) {
            m->power_history_source = 2;
        } else {
            return;
        }
    }
    if (m->power_history_source == 1) {
        mm_history_push(m->snap.powerHistory, &m->snap.powerHistoryCount,
                        m->snap.hasSmcSystemPower ? m->snap.smcSystemPowerW : NAN);
    } else if (m->power_history_source == 2) {
        mm_history_push(m->snap.powerHistory, &m->snap.powerHistoryCount,
                        m->snap.hasSystemPower ? m->snap.systemPowerW : NAN);
    }
}

// MARK: - Public Entry Points

void mm_monitor_sample_light(MMSystemMonitor *m, bool force_sensors, MMMonitorSnapshot *out_snap) {
    if (!m) return;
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
    if (force_sensors || m->light_tick_count == 0 || (now - m->last_power_uptime) >= 6.0) {
        mm_update_power(m);
        m->last_power_uptime = now;
    }
    mm_push_power_history(m);
    m->light_tick_count++;
    if (out_snap) *out_snap = m->snap;
}

void mm_monitor_sample_full(MMSystemMonitor *m,
                            bool force_all,
                            bool include_processes,
                            bool push_history,
                            MMMonitorSnapshot *out_snap) {
    if (!m) return;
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
    if (force_all || (now - m->last_power_uptime) >= 5.0) {
        mm_update_power(m);
        m->last_power_uptime = now;
    }
    if (push_history) {
        mm_push_power_history(m);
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

void mm_monitor_sample_disk_detail(MMSystemMonitor *m, bool force_smart, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    double now = mm_uptime_seconds();
    mm_update_disk_io(m, now);
    // Throttle by last attempt, not success: a failing match must not
    // rerun the IOKit search every tick. last_smart_uptime starts at
    // -1000, so the first attempt still runs immediately.
    if (force_smart || (now - m->last_smart_uptime) >= 60.0) {
        mm_update_disk_smart(m);
        m->last_smart_uptime = now;
    }
    if (out_snap) *out_snap = m->snap;
}
