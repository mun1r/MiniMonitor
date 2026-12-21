#ifndef MM_SYSTEM_MONITOR_H
#define MM_SYSTEM_MONITOR_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MM_HISTORY_LEN    60
#define MM_MAX_TOP_PROCS  5
#define MM_PROC_NAME_MAX  64
#define MM_MAX_CORES      64

typedef enum {
    MMMemoryPressureNormal   = 1,
    MMMemoryPressureWarning  = 2,
    MMMemoryPressureCritical = 4,
} MMMemoryPressure;

/// Type of the primary (default-route) network interface, from
/// SCNetworkInterfaceGetInterfaceType.
typedef enum {
    MMNetInterfaceUnknown  = 0,
    MMNetInterfaceWiFi     = 1,
    MMNetInterfaceEthernet = 2,
    MMNetInterfaceCellular = 3,
    MMNetInterfaceOther    = 4,
} MMNetInterfaceType;

typedef struct {
    pid_t  pid;
    char   name[MM_PROC_NAME_MAX];
    double memoryMB;
    double cpuPercent;
} MMProcessItem;

/// Flat, self-contained snapshot passed by value from background .utility queue to UI.
typedef struct {
    char   chipName[128];
    int    coreCount;

    // CPU
    double cpuUsage;
    double cpuUserPercent;
    double cpuSysPercent;
    int    cpuHistoryCount;
    double cpuHistory[MM_HISTORY_LEN];
    // Per-core usage in Mach processor order (Mac mini M4: 6 E + 4 P).
    int    cpuCoreCount;
    double cpuCorePercent[MM_MAX_CORES];

    // GPU
    bool   gpuAvailable;
    double gpuUsage;
    int    gpuCoreCount;
    int    gpuHistoryCount;
    double gpuHistory[MM_HISTORY_LEN];

    // Memory (Activity Monitor formula: App + Wired + Compressed)
    double           memoryUsedGB;
    double           memoryTotalGB;
    double           memoryPercent;
    // Breakdown from the same vm_statistics64 sample. memoryUsedGB is
    // memAppGB + memWiredGB + memCompressedGB (Activity Monitor formula).
    // memCachedGB is file-backed + purgeable pages (Activity Monitor "Cached Files").
    double           memAppGB;
    double           memWiredGB;
    double           memCompressedGB;
    double           memCachedGB;
    double           memFreeGB;
    double           swapUsedGB;
    double           swapTotalGB;
    MMMemoryPressure memoryPressure;
    int              memHistoryCount;
    double           memHistory[MM_HISTORY_LEN];

    // Network (64-bit NET_RT_IFLIST2)
    char   netInterface[32];
    char   netIPAddress[64];
    MMNetInterfaceType netInterfaceType;
    double netLinkSpeedBps; // ifi_baudrate of the primary interface, 0 if unknown
    // Best Ethernet interface with an IPv4 address, whether or not it is
    // primary, so Ethernet + Wi-Fi can both be shown when both are up.
    bool   ethConnected;
    char   ethInterface[32];
    char   ethIPAddress[64];
    double ethLinkSpeedBps;
    double ethInBps;
    double ethOutBps;
    double netInBps;
    double netOutBps;
    int    netHistoryCount;
    double netHistory[MM_HISTORY_LEN];    // total B/s (in + out)
    double netInHistory[MM_HISTORY_LEN];  // download B/s
    double netOutHistory[MM_HISTORY_LEN]; // upload B/s
    uint64_t netSessionInBytes;
    uint64_t netSessionOutBytes;

    // Wi-Fi (populated via CoreWLAN on sampler queue)
    bool   wifiPowerOn;
    bool   wifiConnected;
    int    wifiRSSI;       // dBm (e.g. -58)
    int    wifiNoise;      // dBm (e.g. -92)
    double wifiTxRateMbps;
    char   wifiInterface[32];
    char   wifiIPAddress[64];
    double wifiInBps;
    double wifiOutBps;

    // Storage, live I/O, and NVMe SMART (I/O & SMART sampled on-demand on Disk detail)
    char     diskName[64];
    double   diskUsedGB;
    double   diskTotalGB;
    double   diskFreeGB;
    double   diskPurgeableGB;
    double   diskPercent;
    double   diskReadBps;
    double   diskWriteBps;
    int      diskIOHistoryCount;
    double   diskReadHistory[MM_HISTORY_LEN];
    double   diskWriteHistory[MM_HISTORY_LEN];
    uint64_t diskSessionReadBytes;
    uint64_t diskSessionWriteBytes;
    bool     hasSmart;
    bool     smartVerified;
    double   smartTotalWrittenTB;
    double   smartTotalReadTB;
    int      smartTempC;
    int      smartHealthPercent;
    uint64_t smartPowerCycles;
    uint64_t smartPowerOnHours;

    // Power (IOReport "Energy Model" SoC breakdown + AppleSMC System/Adapter)
    bool   hasSystemPower;
    double systemPowerW;
    double cpuPowerW;
    double gpuPowerW;
    double anePowerW;
    double dramPowerW;
    bool   hasSmcSystemPower;
    double smcSystemPowerW;
    bool   hasAdapterPower;
    double adapterPowerW;
    int    powerHistoryCount;
    double powerHistory[MM_HISTORY_LEN];

    // Thermal (CPU & GPU temperatures from IOHID + fan speed from AppleSMC)
    bool   hasCpuTemp;
    double cpuTempC;
    bool   hasGpuTemp;
    double gpuTempC;
    bool   hasFan;
    double fanRPM;
    double fanMaxRPM;

    // Optional Top Processes (only sampled when user expands drawer)
    int           topCPUCount;
    MMProcessItem topCPU[MM_MAX_TOP_PROCS];
    int           topRAMCount;
    MMProcessItem topRAM[MM_MAX_TOP_PROCS];
} MMMonitorSnapshot;

typedef struct MMSystemMonitor MMSystemMonitor;

// Threading contract: a monitor is NOT thread-safe. Every mm_monitor_*
// call for one monitor must run on the same serial queue (the app uses its
// sampler queue), including create/destroy. Internal caches (SCDynamicStore,
// interface types) rely on that serialization instead of locks.

MMSystemMonitor *mm_monitor_create(void);
void mm_monitor_destroy(MMSystemMonitor *m);

void mm_monitor_reset_histories(MMSystemMonitor *m);
bool mm_monitor_needs_net_warmup(const MMSystemMonitor *m);
void mm_monitor_handle_wake(MMSystemMonitor *m);

void mm_monitor_record_wifi(MMSystemMonitor *m,
                            bool power_on,
                            bool connected,
                            int rssi,
                            int noise,
                            double tx_rate_mbps,
                            const char *iface_name);

void mm_monitor_sample_light(MMSystemMonitor *m, bool force_sensors, MMMonitorSnapshot *out_snap);
void mm_monitor_sample_full(MMSystemMonitor *m,
                            bool force_all,
                            bool include_processes,
                            bool push_history,
                            MMMonitorSnapshot *out_snap);
void mm_monitor_sample_network_warmup(MMSystemMonitor *m, MMMonitorSnapshot *out_snap);
void mm_monitor_sample_processes(MMSystemMonitor *m, MMMonitorSnapshot *out_snap);
void mm_monitor_sample_disk_detail(MMSystemMonitor *m, bool force_smart, MMMonitorSnapshot *out_snap);

// Pure platform-independent helpers (shared with unit tests)
double mm_clamp(double v, double lo, double hi);
void mm_history_push(double *arr, int *count, double value);
int mm_natural_cmp(const char *a, const char *b);
double mm_energy_unit_scale(const char *unit);
int mm_ioreport_channel_kind(const char *name);
void mm_format_rate(double bps, char *buf, size_t len);
void mm_format_bytes(uint64_t bytes, char *buf, size_t len);
void mm_format_proc_mem(double mb, char *buf, size_t len);
double mm_nvme_data_units_to_tb(uint64_t lo, uint64_t hi);
const char *mm_memory_pressure_label(MMMemoryPressure p);
const char *mm_wifi_quality_label(bool power_on, bool connected, int rssi);

#ifdef __cplusplus
}
#endif

#endif /* MM_SYSTEM_MONITOR_H */
