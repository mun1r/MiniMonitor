#ifndef MINIMONITOR_SYSTEM_MONITOR_INTERNAL_H
#define MINIMONITOR_SYSTEM_MONITOR_INTERNAL_H

#include "SystemMonitor.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <net/if.h>
#include <os/log.h>
#include <stddef.h>
#include <stdint.h>
#include <time.h>

#ifdef kIOMainPortDefault
#define MM_IO_MAIN_PORT kIOMainPortDefault
#else
#define MM_IO_MAIN_PORT MACH_PORT_NULL
#endif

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
    double   name_checked_uptime;
} MMNetIfaceEntry;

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

// Shared helpers (SystemMonitor.c)
os_log_t mm_log(void);
void mm_log_availability(bool *prev, bool now, const char *what);
bool mm_cfnumber_to_double(CFTypeRef ref, double *out);
bool mm_cfnumber_to_int64(CFTypeRef ref, int64_t *out);
bool mm_copy_cfstring(CFTypeRef ref, char *out, size_t cap);
bool mm_cfstring_equals(CFTypeRef ref, CFStringRef expected);

// Thermal & AppleSMC (MonitorThermal.c)
void mm_clear_temp_readings(MMSystemMonitor *m);
void mm_clear_temp_smoothers(MMSystemMonitor *m);
void mm_teardown_hid_temp_client(MMSystemMonitor *m);
bool mm_sensor_setup_complete(MMSystemMonitor *m);
bool mm_enumerate_hid_temp(MMSystemMonitor *m);
void mm_update_temperature(MMSystemMonitor *m);
bool mm_smc_read_key(io_connect_t conn, const char key_str[4], MMSMCKeyData *out_data);
bool mm_smc_read_float(io_connect_t conn, const char key_str[4], double *out_val);
void mm_close_smc(MMSystemMonitor *m);
bool mm_setup_smc(MMSystemMonitor *m);
void mm_update_fan(MMSystemMonitor *m);

// Power & IOReport (MonitorPower.c)
void mm_clear_soc_power(MMSystemMonitor *m);
void mm_teardown_ioreport(MMSystemMonitor *m);
bool mm_ensure_ioreport(MMSystemMonitor *m, double now_uptime);
void mm_update_power(MMSystemMonitor *m);
void mm_record_power_history(MMSystemMonitor *m);

// Disk, live I/O & NVMe SMART (MonitorDisk.c)
void mm_update_disk(MMSystemMonitor *m);
bool mm_read_disk_driver_samples(MMDiskDriverSample *samples, int *out_count);
void mm_update_disk_io(MMSystemMonitor *m, double now_uptime);
void mm_clear_smart_snapshot(MMSystemMonitor *m);
void mm_update_disk_smart(MMSystemMonitor *m);

// Network (MonitorNetwork.c)
void mm_update_network(MMSystemMonitor *m,
                       bool refresh_ip,
                       bool push_history,
                       bool replace_last,
                       bool commit_baseline,
                       double now_uptime);

#endif
