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

typedef struct {
    pid_t  pid;
    char   name[MM_PROC_NAME_MAX];
    double memoryMB;
    double cpuPercent;
} MMProcessItem;

// One temperature card reading. `celsius` is the display value (trailing-mean
// smoothed for hotspots, the aggregate itself otherwise); `rawCelsius` is the
// unsmoothed aggregate of the latest sample. When `available` is false the UI
// must show "--", never 0. `source` is MM_TEMP_SOURCE_* below; which fallback
// a non-primary source means depends on the card (see SystemMonitor.c).
typedef struct {
    bool   available;
    double celsius;
    double rawCelsius;
    int    validCount;
    int    expectedCount;
    int    source;
} MMTempReading;

#define MM_TEMP_SOURCE_NONE     0
#define MM_TEMP_SOURCE_PRIMARY  1
#define MM_TEMP_SOURCE_FALLBACK 2
#define MM_TEMP_SOURCE_LAST     3

/// Flat, self-contained snapshot passed by value from background .utility queue to UI.
typedef struct {
    int    coreCount;

    // CPU
    bool   cpuAvailable;
    double cpuUsage;
    int    cpuHistoryCount;
    double cpuHistory[MM_HISTORY_LEN];
    // Per-core usage in Mach processor order (Mac mini M4: 6 E + 4 P).
    int    cpuCoreCount;
    double cpuCorePercent[MM_MAX_CORES];

    // GPU. gpuHistory uses NAN for unavailable samples so chart time stays aligned.
    bool   gpuAvailable;
    double gpuUsage;
    int    gpuHistoryCount;
    double gpuHistory[MM_HISTORY_LEN];

    // Memory (Activity Monitor formula: App + Wired + Compressed)
    bool             memoryAvailable;
    bool             swapAvailable;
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
    double           swapUsedGB;
    double           swapTotalGB;
    MMMemoryPressure memoryPressure;
    int              memHistoryCount;
    double           memHistory[MM_HISTORY_LEN];

    // Network (64-bit NET_RT_IFLIST2)
    bool   networkAvailable;
    bool   networkIPAvailable;
    char   netInterface[32];
    char   netIPAddress[64];
    // Best Ethernet interface with an IPv4 address, whether or not it is
    // primary, so Ethernet + Wi-Fi can both be shown when both are up.
    bool   ethConnected;
    char   ethInterface[32];
    char   ethIPAddress[64];
    double ethLinkSpeedBps;
    // Reserved for a future per-interface rate display on the Network
    // detail page; sampled but not shown yet.
    double ethInBps;
    double ethOutBps;
    double netInBps;
    double netOutBps;
    int    netHistoryCount;
    double netInHistory[MM_HISTORY_LEN];  // download B/s
    double netOutHistory[MM_HISTORY_LEN]; // upload B/s
    uint64_t netSessionInBytes;
    uint64_t netSessionOutBytes;

    // Wi-Fi (populated via CoreWLAN on sampler queue)
    bool   wifiPowerOn;
    bool   wifiConnected;
    int    wifiRSSI;       // dBm (e.g. -58)
    // Reserved for a future Wi-Fi link-quality display on the Network
    // detail page; sampled but not shown yet.
    int    wifiNoise;      // dBm (e.g. -92)
    double wifiTxRateMbps;
    char   wifiInterface[32];
    char   wifiIPAddress[64];
    // Reserved, see ethInBps above.
    double wifiInBps;
    double wifiOutBps;

    // Storage, live I/O, and NVMe SMART (I/O & SMART sampled on-demand on Disk detail)
    bool     diskAvailable;
    bool     diskIOAvailable;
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

    // Thermal. Sensor mapping measured on this Mac mini M4 (SMC key + IOHID
    // probe, idle/gpu/disk/cpu phases): one representation tier per card,
    // never a mix of offset-duplicate tiers. Hotspot = max of the hotspot
    // tier, representative = median of the low tier, SoC/PMU die = median of
    // IOHID "PMU tdie*" (not a CPU temperature), SSD = median of NAND + TH*.
    MMTempReading pCoreHotspot;
    MMTempReading pCoreRepresentative;
    MMTempReading eCoreHotspot;
    MMTempReading eCoreRepresentative;
    MMTempReading gpuHotspot;
    MMTempReading gpuRepresentative;
    MMTempReading socDie;
    MMTempReading pmu2Die;
    MMTempReading ssdTemp;
    bool   hasFan;
    double fanRPM;
    double fanMaxRPM;

    // Optional Top Processes (only sampled when user expands drawer)
    bool          processesAvailable;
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
// AppleCLPC aggregate energy report IDs for the standard M4 (T8132) on
// macOS 27, in CPU/GPU/ANE/DRAM/DCS/package order. False for any other
// driver or OS major version: unknown counters are never guessed.
bool mm_clpc_m4_energy_ids(const char *bundle_id, int os_major,
                           uint64_t out_ids[6]);
// A SoC breakdown is only a reading when the always-on rails moved and no
// rail shows a frozen-counter catch-up jump. package_w is used only when
// has_package is true; otherwise the package is the component sum.
bool mm_soc_power_sample_is_plausible(double cpu_w, double gpu_w,
                                      double ane_w, double dram_w,
                                      double package_w, bool has_package,
                                      double elapsed_seconds);
void mm_format_rate(double bps, char *buf, size_t len);
void mm_format_bytes(uint64_t bytes, char *buf, size_t len);
void mm_format_proc_mem(double mb, char *buf, size_t len);
double mm_nvme_data_units_to_tb(uint64_t lo, uint64_t hi);
const char *mm_memory_pressure_label(MMMemoryPressure p);
const char *mm_wifi_quality_label(bool power_on, bool connected, int rssi);

// Temperature sensor mapping (pure logic, unit-tested). Group ids returned by
// mm_temp_group_for_smc_key; MM_TEMP_GROUP_NONE means "not a mapped sensor"
// (constant/calibration/duplicate-tier/board keys are deliberately unmapped).
#define MM_TEMP_GROUP_NONE        0
#define MM_TEMP_GROUP_P_HOTSPOT   1
#define MM_TEMP_GROUP_P_MIDDLE    2
#define MM_TEMP_GROUP_P_REP       3
#define MM_TEMP_GROUP_E_HOTSPOT   4
#define MM_TEMP_GROUP_E_MIDDLE    5
#define MM_TEMP_GROUP_E_REP       6
#define MM_TEMP_GROUP_GPU_HOTSPOT 7
#define MM_TEMP_GROUP_GPU_REP     8
#define MM_TEMP_GROUP_SOC_SMC     9
#define MM_TEMP_GROUP_PMU2_SMC    10
#define MM_TEMP_GROUP_SSD_SMC     11
#define MM_TEMP_GROUP_P_TCMZ      12
#define MM_TEMP_GROUP_COUNT       13

// IOHID Product classification (exact match, no substrings).
#define MM_IOHID_TEMP_NONE 0
#define MM_IOHID_TEMP_PMU  1
#define MM_IOHID_TEMP_PMU2 2
#define MM_IOHID_TEMP_NAND 3

#define MM_TEMP_AGG_MAX    1
#define MM_TEMP_AGG_MEDIAN 2

int mm_temp_group_for_smc_key(const char key[4]);
int mm_temp_group_expected_count(int group);
int mm_temp_group_min_valid(int group);
int mm_iohid_temp_kind(const char *product);
// Aggregate after dropping non-finite / sentinel values outside 10..125 C.
// Returns false (and validCount < minValid) when too few sensors answered.
bool mm_temp_aggregate(const double *values, int count, int mode, int min_valid,
                       double *out_celsius, int *out_valid_count);
// Mean of samples with timestamp in (now - window, now]; false when empty.
bool mm_temp_trailing_mean(const double *times, const double *values, int count,
                           double now, double window_seconds, double *out_mean);
// Decode an AppleSMC payload by its fourcc data type ("flt ", "sp78"/"fpXY",
// "fpe2", "ui8 "). Unknown types and non-finite results are rejected.
bool mm_smc_decode_value(uint32_t data_type, const uint8_t *bytes, uint32_t size,
                         double *out_value);

#ifdef __cplusplus
}
#endif

#endif /* MM_SYSTEM_MONITOR_H */
