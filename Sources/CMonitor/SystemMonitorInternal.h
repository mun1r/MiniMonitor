#ifndef MINIMONITOR_SYSTEM_MONITOR_INTERNAL_H
#define MINIMONITOR_SYSTEM_MONITOR_INTERNAL_H

#include "SystemMonitor.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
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

// AppleSMC user-client ABI (80 bytes, selector kSMCHandleYPCEvent = 2),
// used only for PSTR/PDTR total system/adapter power.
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

// Private IOReport (libIOReport.dylib), resolved with dlopen/dlsym so a
// future macOS removing it degrades cleanly to "power unavailable".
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

struct MMSystemMonitor {
    MMMonitorSnapshot snap;

    mach_port_t host_port;
    double      vm_page_size;
    bool        vm_page_size_known;
    uint64_t    physical_memory_bytes;
    mach_timebase_info_data_t timebase;

    // CPU previous ticks
    processor_info_array_t prev_cpu_info;
    mach_msg_type_number_t prev_cpu_info_count;

    // CPU detail only. Scratch buffers are reused while visible and
    // released on exit; no per-process work in background/other pages.
    bool             system_detail_visible;
    MMProcCPUSample *prev_procs;
    MMProcCPUSample *curr_procs;
    pid_t           *proc_pids;
    int              prev_proc_count;
    int              prev_proc_cap;
    int              curr_proc_cap;
    int              proc_pid_cap;
    double           last_proc_attempt_uptime;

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
    double   last_top_mem_uptime;
    double   last_power_uptime;
    // Bounded-backoff retry state for IOReport subscription and SMC reopen.
    MMSetupRetryState ioreport_setup_retry;
    MMSetupRetryState smc_reopen_retry;
    int               current_thermal_state;
    int               smc_power_failures;
    MMInterfaceTypeCache interface_type_cache;

    // Disk live I/O per-driver state
    MMDiskIOState disk_io_state;

    // Locked power-history source + consecutive-failure count for relock
    MMPowerHistoryState power_history_state;

    // Cached AppleSMC connection (total system/adapter power only)
    io_connect_t smc_conn;
    bool         logged_power_ok;

    // IOReport Energy Model / CLPC subscription (SoC package total power fallback)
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
bool mm_cfnumber_to_int64(CFTypeRef ref, int64_t *out);
bool mm_copy_cfstring(CFTypeRef ref, char *out, size_t cap);
bool mm_cfstring_equals(CFTypeRef ref, CFStringRef expected);

// Power, AppleSMC (PSTR/PDTR) & IOReport (MonitorPower.c)
bool mm_open_smc(MMSystemMonitor *m);
void mm_clear_soc_power(MMSystemMonitor *m);
void mm_teardown_ioreport(MMSystemMonitor *m);
bool mm_ensure_ioreport(MMSystemMonitor *m, double now_uptime);
void mm_update_power(MMSystemMonitor *m);
void mm_record_power_history(MMSystemMonitor *m);

// Disk, live I/O & NVMe SMART (MonitorDisk.c)
void mm_update_disk(MMSystemMonitor *m);
void mm_update_external_volumes(MMSystemMonitor *m);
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
