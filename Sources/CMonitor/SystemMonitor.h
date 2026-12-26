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

typedef enum {
    MMMemoryPressureUnknown  = 0,
    MMMemoryPressureNormal   = 1,
    MMMemoryPressureWarning  = 2,
    MMMemoryPressureCritical = 4,
} MMMemoryPressure;

#define MM_MAX_CPU_CORES         64
#define MM_MAX_TOP_PROCESSES     5
#define MM_MAX_TOP_MEM_PROCESSES 10
#define MM_MAX_EXTERNAL_VOLUMES  4

typedef struct {
    int32_t pid;
    char    name[64];
    double  cpuPercent;
} MMTopProcess;

typedef struct {
    int32_t  pid;
    char     name[64];
    uint64_t footprintBytes;
    int32_t  processCount;
} MMTopMemProcess;

typedef struct {
    char   name[64];
    double totalGB;
    double availableGB;
    double usedPercent;
} MMExternalVolume;

/// Flat, self-contained snapshot passed by value from background .utility queue to UI.
typedef struct {
    // CPU (overall always; per-core, load average and top processes on CPU detail)
    bool         cpuAvailable;
    double       cpuUsage;
    int          cpuCoreCount;
    double       cpuCoreUsage[MM_MAX_CPU_CORES];
    bool         loadAvgAvailable;
    double       loadAvg[3];
    // Available iff a readable process had a comparable delta. Entries
    // rank measured processes (not necessarily all system processes).
    bool         topProcessesAvailable;
    int          topProcessCount; // may be zero if all measured rates <0.1%
    MMTopProcess topProcesses[MM_MAX_TOP_PROCESSES];
    int          cpuHistoryCount;
    double       cpuHistory[MM_HISTORY_LEN];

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
    // On-demand top memory processes by physical footprint (Memory Processes page).
    bool             topMemProcessesAvailable;
    int              topMemProcessCount;
    MMTopMemProcess  topMemProcesses[MM_MAX_TOP_MEM_PROCESSES];

    // Network (64-bit NET_RT_IFLIST2)
    bool   networkAvailable;
    bool   networkRateAvailable;
    int    networkUnavailableReason; // MM_NETWORK_REASON_*
    bool   networkIPLookupAvailable; // getifaddrs succeeded
    bool   networkHasIPv4;           // a usable IPv4 address exists
    char   netInterface[32];
    char   netIPAddress[64];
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

    // Storage, live I/O, and NVMe SMART (I/O & SMART sampled on-demand on
    // Disk detail). Volume fields describe the root volume only; live I/O
    // and session totals cover all physical non-virtual drives; SMART is
    // bound to the internal SSD only.
    bool     diskAvailable;
    bool     diskIOAvailable;
    bool     diskIORateAvailable;
    int      diskIOUnavailableReason; // MM_DISK_IO_REASON_*
    char     diskName[64];
    char     diskFormat[64];
    bool     diskVolumeInternalKnown;
    bool     diskVolumeIsInternal;
    double   diskUsedGB;
    double   diskTotalGB;
    double   diskFreeGB;
    bool     diskPurgeableAvailable;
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
    int      smartUnavailableReason; // MM_SMART_REASON_* when !hasSmart
    bool     smartStatusOK;
    bool     smartTempAvailable;
    char     smartModel[64];
    int      smartCriticalWarning;
    double   smartTotalWrittenTB;
    double   smartTotalReadTB;
    int      smartTempC;
    int      smartPercentageUsed;
    int      smartWearRemainingPercent;
    int      smartAvailableSparePercent;
    int      smartAvailableSpareThresholdPercent;
    uint64_t smartMediaErrors;
    uint64_t smartPowerCycles;
    uint64_t smartPowerOnHours;
    int              externalVolumeCount;
    MMExternalVolume externalVolumes[MM_MAX_EXTERNAL_VOLUMES];

    // Total Power (AppleSMC System/Adapter + IOReport/CLPC SoC package fallback).
    // Headline presentation is derived by mm_power_presentation() so overview
    // and Thermal & Power detail never disagree on source.
    bool   hasSoCPackagePower;
    double socPackagePowerW;
    bool   hasSmcSystemPower;
    double smcSystemPowerW;
    bool   hasAdapterPower;
    double adapterPowerW;
    int    powerHistorySource;
    int    powerHistoryCount;
    double powerHistory[MM_HISTORY_LEN];
    // ProcessInfo.ThermalState raw value at each history point (-1 = gap).
    int    powerHistoryThermalStates[MM_HISTORY_LEN];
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
// Opt in only while the CPU detail page is visible. Call on the sampler
// queue before sampling and on page exit/close. False clears cached detail
// and process baselines immediately. Light/alerts samples and wake also
// disable this opt-in; explicitly enable it again if the page is visible.
void mm_monitor_set_system_detail_visible(MMSystemMonitor *m, bool visible);

void mm_monitor_record_wifi(MMSystemMonitor *m,
                            bool power_on,
                            bool connected,
                            int rssi,
                            int noise,
                            double tx_rate_mbps,
                            const char *iface_name);

// thermal_state_raw is ProcessInfo.ThermalState.rawValue sampled by
// Swift on the sampling queue; it is recorded with each power-history point.
void mm_monitor_sample_light(MMSystemMonitor *m, bool force_sensors,
                             int thermal_state_raw,
                             MMMonitorSnapshot *out_snap);
// Per-call refresh attempts (not cached availability). Swift uses these to
// count each independent observation exactly once, including failed reads.
typedef struct {
    bool networkAttempted;
    bool diskAttempted;
} MMStatusRefresh;

MMStatusRefresh mm_monitor_sample_full(MMSystemMonitor *m,
                                       bool force_all,
                                       bool push_history,
                                       int thermal_state_raw,
                                       MMMonitorSnapshot *out_snap);
// Background alerts: refresh IP and volume capacity on this tick while
// keeping light-mode sensor cadence and adding exactly one history point.
MMStatusRefresh mm_monitor_sample_alerts(MMSystemMonitor *m,
                                        int thermal_state_raw,
                                        MMMonitorSnapshot *out_snap);
void mm_monitor_sample_network_warmup(MMSystemMonitor *m, MMMonitorSnapshot *out_snap);
// SMART attempts are throttled inside the sampler (60 s by attempt, first
// attempt immediate); opening the Disk page never bypasses the throttle.
// Returns whether SMART was actually attempted on this call.
bool mm_monitor_sample_disk_detail(MMSystemMonitor *m, MMMonitorSnapshot *out_snap);
// SMART only: no disk I/O enumeration, baseline or history mutation.
bool mm_monitor_sample_smart(MMSystemMonitor *m, MMMonitorSnapshot *out_snap);
// On-demand top-10 memory processes by physical footprint
// (proc_pid_rusage ri_phys_footprint). Throttled to 5 s unless force=true.
void mm_monitor_sample_memory_processes(MMSystemMonitor *m, bool force,
                                        MMMonitorSnapshot *out_snap);

// Pure platform-independent helpers (shared with unit tests)
// Full-mode IP retry: 4 s when missing, otherwise 15 s; capacity 30 s.
// A requested status tick bypasses both throttles, not sensor cadence.
MMStatusRefresh mm_status_refresh_due(bool full_mode, bool force_status,
                                     bool missing_ipv4, double ip_age,
                                     double disk_age);
double mm_clamp(double v, double lo, double hi);
// Approximate the acquisition time of a counter read, not its caller's tick.
double mm_sample_midpoint(double begin, double end);
void mm_history_push(double *arr, int *count, double value);
// Joules per unit, or -1 for an unknown/absent unit label: an unknown
// scale is never guessed (it could be off by orders of magnitude).
double mm_energy_unit_scale(const char *unit);
int mm_ioreport_channel_kind(const char *name);
// Required-component validation for one IOReport source. saw[] is
// indexed by mm_ioreport_channel_kind (1 CPU, 2 GPU, 3 ANE, 4 DRAM,
// 5 GPU fallback, 6 package, 7 DCS). A breakdown needs CPU, GPU
// (either rail), ANE, and DRAM; a package-only reading needs the
// package rail. Missing components are unavailable, never 0 W.
bool mm_ioreport_breakdown_complete(const bool saw[8]);
bool mm_ioreport_package_available(const bool saw[8]);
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

// Shared headline-power presentation (pure logic, unit-tested). SMC PSTR
// (whole-system) is preferred; IOReport/CLPC SoC package is the fallback.
// A source flagged available but carrying a non-finite or non-positive
// value is treated as unavailable. Wattage deliberately carries no
// severity: Apple publishes no warning/hot watt thresholds for this
// machine, so the UI colors Power from ProcessInfo.ThermalState instead.
#define MM_POWER_SOURCE_NONE        0
#define MM_POWER_SOURCE_SYSTEM_SMC  1
#define MM_POWER_SOURCE_SOC_IOREPORT 2

typedef struct {
    bool   available;
    int    source;    // MM_POWER_SOURCE_*
    double watts;     // 0 when unavailable; UI must show "--", never 0 W
} MMPowerPresentation;

MMPowerPresentation mm_power_presentation(bool has_smc_system_power,
                                          double smc_system_power_w,
                                          bool has_soc_power,
                                          double soc_power_w);
// "System" / "SoC" / "Power" (unavailable). Unknown sources map to
// the unavailable label.
const char *mm_power_source_label(int source);
// Visible Power-detail chart label, including its approximate span.
// Power points are pushed only on actual power updates (about every
// 5 s with the popover open, 6 s in background light sampling), so 60
// points span roughly 5-6 minutes, not the 2 minutes of the 2 s charts.
const char *mm_power_history_label(int source);
// Adapter sublabel: a positive PDTR reading proves the adapter is
// delivering power; PD0R is an equivalent fallback on this Mac16,10
// (2026-12-22 probe: raw bytes and values identical to PDTR in every
// idle/load/cooldown sample, ratio 1.000 throughout), so a positive
// PD0R proves the same. Because the two keys alias one rail, the
// fallback may not help if their shared source fails. A missing
// reading proves nothing about the plug on this battery-less Mac
// mini, so it must not claim "Connected" (or "unplugged").
const char *mm_adapter_power_label(bool has_adapter_power);

// Power-history source lock/relock state (pure logic, unit-tested).
// The chart locks to the first available source (SMC preferred) so it
// never mixes whole-system and SoC-package points. A locked source that
// fails at actual power-update opportunities pushes NAN gaps; after
// MM_POWER_HISTORY_RELOCK_FAILURES consecutive failures with the other
// source available, history relocks to that source and is cleared
// before its first point, so old-source points are never relabeled.
// At the 5-6 s power cadence the bound is about 10-12 s from the first
// failed update to relock. Non-update ticks never push or count.
#define MM_POWER_HISTORY_RELOCK_FAILURES 3

typedef struct {
    int source;               // MM_POWER_SOURCE_*, NONE before first lock
    int consecutive_failures; // failed update opportunities for `source`
} MMPowerHistoryState;

typedef struct {
    bool   push_point;    // append `value` (may be NAN) to the chart
    bool   clear_history; // drop existing points before appending
    bool   relocked;      // source switched on this update
    int    source;        // history source after this update
    double value;         // watts, or NAN for a gap
} MMPowerHistoryDecision;

void mm_power_history_state_init(MMPowerHistoryState *state);
// Wake/reset: forget the lock and failure count. The caller clears the
// chart points at the same time, so no pre-sleep point survives.
void mm_power_history_state_reset(MMPowerHistoryState *state);
MMPowerHistoryDecision mm_power_history_state_update(
    MMPowerHistoryState *state, bool power_updated,
    bool has_smc_system_power, double smc_system_power_w,
    bool has_soc_power, double soc_power_w);

// Setup-retry backoff (pure logic, unit-tested). A failed subsystem is
// retried after 10/20/40/80/160 s, capped at 300 s, instead of every
// sampler tick or never again. Wake forces the next attempt due without
// forgetting the failure count, so a still-broken subsystem backs off
// again after that prompt post-wake attempt. Success resets the state.
typedef struct {
    int    consecutive_failures;
    double next_attempt_uptime; // CLOCK_UPTIME_RAW seconds; 0 = due now
} MMSetupRetryState;

void mm_setup_retry_state_init(MMSetupRetryState *state);
double mm_setup_retry_delay_seconds(int consecutive_failures);
bool mm_setup_retry_due(const MMSetupRetryState *state, double now_uptime);
// Record a failed attempt at `now_uptime`; returns the delay until the
// next attempt is due.
double mm_setup_retry_record_failure(MMSetupRetryState *state,
                                     double now_uptime);
void mm_setup_retry_record_success(MMSetupRetryState *state);
void mm_setup_retry_force_due(MMSetupRetryState *state);

// Interface-type cache (pure logic, unit-tested). Authoritative
// SystemConfiguration classifications (Ethernet/Wi-Fi/cellular) are
// cached for 5 minutes; fallback classifications and "Other" only for
// 15 s, so a USB/Thunderbolt Ethernet that appears before its
// SystemConfiguration entry is ready is reclassified promptly instead
// of being locked to Other until relaunch, and a BSD name reused by a
// different adapter is revalidated. Wake invalidates the whole cache.
// The cache must hold every tracked interface (MM_MAX_NET_IFACES in
// SystemMonitorInternal.h): at 8 slots, the >8 up non-physical interfaces on
// Khan's Mac (awdl/llw/bridge/utun/anpi/...) evicted each other every
// 2 s tick and each miss re-ran a full SCNetworkInterfaceCopyAll(),
// which a process sample showed dominating background CPU.
#define MM_INTERFACE_TYPE_CACHE_SIZE        64
#define MM_INTERFACE_TYPE_POSITIVE_TTL_SECONDS 300.0
#define MM_INTERFACE_TYPE_FALLBACK_TTL_SECONDS 15.0

typedef enum {
    MM_INTERFACE_TYPE_UNKNOWN  = 0,
    MM_INTERFACE_TYPE_WIFI     = 1,
    MM_INTERFACE_TYPE_ETHERNET = 2,
    MM_INTERFACE_TYPE_CELLULAR = 3,
    MM_INTERFACE_TYPE_OTHER    = 4,
} MMNetInterfaceType;

typedef struct {
    char   name[32];
    int    type; // MMNetInterfaceType
    bool   authoritative;
    double expires_uptime;
} MMInterfaceTypeCacheEntry;

typedef struct {
    MMInterfaceTypeCacheEntry entries[MM_INTERFACE_TYPE_CACHE_SIZE];
} MMInterfaceTypeCache;

void mm_interface_type_cache_init(MMInterfaceTypeCache *cache);
void mm_interface_type_cache_invalidate(MMInterfaceTypeCache *cache);
// True (and *out_type set) only for an unexpired entry. Expired entries
// are cleared so a stale classification is never returned.
bool mm_interface_type_cache_lookup(MMInterfaceTypeCache *cache,
                                    const char *bsd_name, double now_uptime,
                                    MMNetInterfaceType *out_type);
// Unknown is never stored. `authoritative` means the type came from a
// SystemConfiguration entry for this BSD name, not from a fallback
// guess (CoreWLAN Wi-Fi name, pdp_ip prefix, or no entry at all).
void mm_interface_type_cache_store(MMInterfaceTypeCache *cache,
                                   const char *bsd_name,
                                   MMNetInterfaceType type,
                                   bool authoritative, double now_uptime);

// Interface index->name validation cadence (pure logic, unit-tested).
// The sampler caches each tracked interface's BSD name and only
// re-resolves it with if_indextoname() on this cadence (and on wake),
// so index reuse by a different interface is still caught promptly
// without a lookup per interface per 2 s tick.
#define MM_INTERFACE_NAME_CHECK_INTERVAL_SECONDS 15.0
bool mm_interface_name_check_due(double last_checked_uptime,
                                 double now_uptime);

// UX state timing (pure logic, unit-tested). Timestamps are wall-clock
// seconds supplied by Swift (Date.timeIntervalSince1970), so a long sleep
// expires the detail-page restore window instead of looking like a brief
// popover close. A small negative age (clock adjustment) is treated as
// just-now rather than expiring state or formatting a negative age.
bool mm_elapsed_within_window(double start_seconds, double now_seconds,
                              double window_seconds);
// "just now" / "2 min ago" / "1 h ago" for a retained speed-test result.
// Invalid input reads as "just now"; callers separately enforce expiry.
void mm_format_age(double age_seconds, char *buf, size_t len);

void mm_format_rate(double bps, char *buf, size_t len);
// networkQuality throughput validation/formatting (pure logic, unit-tested).
// The man page defines dl_throughput/ul_throughput in bits per second.
// Both directions must be present (the Swift JSON layer enforces presence
// and numeric type), finite, nonnegative, at most 1 Tbit/s as a sanity
// bound, and not both zero. One exact zero is a valid measurement when
// the other direction moved.
bool mm_speed_test_throughputs_valid(double download_bps, double upload_bps);
// Adaptive Mbps value without the unit: "<0.01" for a positive value too
// small for two decimals, two decimals below 1, one decimal below 10,
// integer at/above 10 (rounding-aware at the boundaries, so a positive
// value never displays as 0). Invalid input formats as "--".
void mm_format_mbps_value(double bits_per_second, char *buf, size_t len);
void mm_format_bytes(uint64_t bytes, char *buf, size_t len);
// "1d 4h 26m" / "4h 26m" / "26m"; invalid input reads as "0m".
void mm_format_uptime(double seconds, char *buf, size_t len);
// Negotiated link speed as "1 Gbps" / "2.5 Gbps" / "100 Mbps"; invalid
// input reads as "-".
void mm_format_link_speed(double bits_per_second, char *buf, size_t len);
// ProcessInfo.ThermalState raw value (nominal 0, fair 1, serious 2,
// critical 3) as a label; unknown values read as "Unknown", never a
// guessed "Normal".
const char *mm_thermal_state_label(int raw_state);
double mm_nvme_data_units_to_tb(uint64_t lo, uint64_t hi);
// Saturate a 128-bit NVMe counter (lo/hi words) to uint64_t.
uint64_t mm_u128_saturate_u64(uint64_t lo, uint64_t hi);
// Wear remaining is 100 - percentage used, clamped to 0..100. It is not a
// general "health" score.
int mm_smart_wear_remaining_percent(int percentage_used);
// Status OK only when no critical warning, no media errors, spare is at or
// above its threshold, and percentage used is below 100.
bool mm_smart_status_ok(int critical_warning, int available_spare_percent,
                        int available_spare_threshold_percent,
                        int percentage_used, uint64_t media_errors);
// Range/plausibility validation for one NVMe SMART log page: percent
// fields must be 0..100 and an all-zero log is invalid data, not a
// healthy drive. Temperature validity is separate (0 C is a real
// reading when the Kelvin value is in range).
bool mm_smart_log_is_valid(int available_spare_percent,
                           int available_spare_threshold_percent,
                           int percentage_used, int temperature_kelvin,
                           bool any_counter_nonzero);
bool mm_smart_temperature_is_valid(int temperature_kelvin);
int mm_nvme_kelvin_to_celsius(int kelvin);

// Why live disk I/O or its rate is unavailable. Only distinctions the
// sampler actually proves are named; wake and a first baseline share
// BASELINE because the state machine cannot tell them apart after rate
// continuity is invalidated.
#define MM_DISK_IO_REASON_NONE             0
#define MM_DISK_IO_REASON_BASELINE         1
#define MM_DISK_IO_REASON_DRIVER_SET_CHANGED 2
#define MM_DISK_IO_REASON_COUNTER_RESET    3
#define MM_DISK_IO_REASON_INTERVAL_TOO_SHORT 4
#define MM_DISK_IO_REASON_INTERVAL_TOO_LONG  5
#define MM_DISK_IO_REASON_ENUMERATION_FAILED 6
const char *mm_disk_io_unavailable_label(int reason);

// Why internal-SSD SMART is unavailable, as proven by the candidate
// search/read path. NOT_CHECKED is the pre-first-attempt snapshot state.
#define MM_SMART_REASON_NONE               0
#define MM_SMART_REASON_NOT_CHECKED        1
#define MM_SMART_REASON_SEARCH_FAILED      2
#define MM_SMART_REASON_NO_INTERNAL_SSD    3
#define MM_SMART_REASON_AMBIGUOUS_INTERNAL 4
#define MM_SMART_REASON_READ_FAILED        5
#define MM_SMART_REASON_INVALID_DATA       6
const char *mm_smart_unavailable_label(int reason);

// Why the network rate is unavailable. Session totals stay valid
// whenever the counter enumeration itself succeeded; only the rate
// (and its chart point) is unavailable, never a fabricated 0 B/s.
#define MM_NETWORK_REASON_NONE               0
#define MM_NETWORK_REASON_BASELINE           1
#define MM_NETWORK_REASON_INTERFACE_SET_CHANGED 2
#define MM_NETWORK_REASON_COUNTER_RESET      3
#define MM_NETWORK_REASON_INTERVAL_TOO_SHORT 4
#define MM_NETWORK_REASON_INTERVAL_TOO_LONG  5
#define MM_NETWORK_REASON_ENUMERATION_FAILED 6
#define MM_NETWORK_REASON_NO_INTERFACE       7
const char *mm_network_unavailable_label(int reason);

// Per-interface network counter state (pure logic, unit-tested),
// mirroring the disk I/O state machine: identity is interface index +
// name, session segments finalize on removal/reset per direction, and
// a rate is produced only for an unchanged selected set with no reset
// and a 0.1..15 s interval. Wake/long gaps break rate continuity
// without erasing session bytes.
#define MM_MAX_NETWORK_INTERFACES 32

typedef struct {
    uint64_t identity; // index + name hash; 0 is invalid
    uint64_t in_bytes;
    uint64_t out_bytes;
} MMNetworkInterfaceSample;

typedef struct {
    uint64_t identity;
    uint64_t session_base_in;
    uint64_t session_base_out;
    uint64_t prev_in;
    uint64_t prev_out;
} MMNetworkInterfaceState;

typedef struct {
    MMNetworkInterfaceState interfaces[MM_MAX_NETWORK_INTERFACES];
    int      interface_count;
    uint64_t finalized_in_bytes;
    uint64_t finalized_out_bytes;
    bool     has_rate_baseline;
    double   last_sample_uptime;
    int      rate_unavailable_reason; // MM_NETWORK_REASON_*
} MMNetworkState;

typedef struct {
    bool     available;
    bool     rate_available;
    int      unavailable_reason; // MM_NETWORK_REASON_*
    double   in_bps;
    double   out_bps;
    uint64_t session_in_bytes;
    uint64_t session_out_bytes;
} MMNetworkResult;

void mm_network_state_init(MMNetworkState *state);
void mm_network_state_invalidate_rate(MMNetworkState *state);
// Fold one selected-interface enumeration into the state. With
// commit=false (popover-open warmup) the rate is computed against the
// existing baseline without advancing it or adding session bytes, so
// the next timer point still averages over its full interval.
bool mm_network_state_update(MMNetworkState *state,
                             const MMNetworkInterfaceSample *samples,
                             int sample_count, double now_uptime,
                             bool commit, MMNetworkResult *out_result);

// Per-driver disk I/O state (pure logic, unit-tested). Identity is the
// IORegistry entry ID of each IOBlockStorageDriver; counters are never
// summed across drivers before baselining, so plug/unplug/reset cannot
// erase or invent session bytes.
#define MM_MAX_DISK_DRIVERS 32

typedef struct {
    uint64_t registry_id;
    uint64_t read_bytes;
    uint64_t write_bytes;
} MMDiskDriverSample;

typedef struct {
    uint64_t registry_id;
    uint64_t session_base_read;
    uint64_t session_base_write;
    uint64_t prev_read;
    uint64_t prev_write;
} MMDiskDriverState;

typedef struct {
    MMDiskDriverState drivers[MM_MAX_DISK_DRIVERS];
    int      driver_count;
    uint64_t finalized_read_bytes;
    uint64_t finalized_write_bytes;
    bool     has_rate_baseline;
    double   last_sample_uptime;
    int      rate_unavailable_reason; // MM_DISK_IO_REASON_*
} MMDiskIOState;

typedef struct {
    bool     available;
    bool     rate_available;
    int      unavailable_reason; // MM_DISK_IO_REASON_*
    double   read_bps;
    double   write_bps;
    uint64_t session_read_bytes;
    uint64_t session_write_bytes;
} MMDiskIOResult;

void mm_disk_io_state_init(MMDiskIOState *state);
// Break rate continuity (wake, enumeration failure) without touching the
// per-driver session baselines or finalized session bytes.
void mm_disk_io_state_invalidate_rate(MMDiskIOState *state);
// Fold one enumeration of physical non-virtual drivers into the state.
// Returns false (result zeroed, session state preserved, rate continuity
// broken) for an empty/oversized set or zero/duplicate registry IDs: a
// partial total is never reported. A rate is produced only for an
// unchanged driver set with no counter reset and an elapsed interval of
// 0.1..15 s since the previous successful sample; otherwise the session
// totals are still valid and rate_available is false (show N/A, push a
// NAN history gap, never a fabricated 0 B/s).
bool mm_disk_io_state_update(MMDiskIOState *state,
                             const MMDiskDriverSample *samples, int sample_count,
                             double now_uptime, MMDiskIOResult *out_result);

const char *mm_memory_pressure_label(MMMemoryPressure p);
// kern.memorystatus_vm_pressure_level raw values are the enum values
// above (1 Normal, 2 Warning, 4 Critical); anything else is Unknown,
// never a guessed Normal.
MMMemoryPressure mm_memory_pressure_from_raw(int32_t raw);
const char *mm_wifi_quality_label(bool power_on, bool connected, int rssi);

// AppleSMC response acceptance (pure logic, unit-tested): the proven
// contract on the target Mac is KERN_SUCCESS plus a zero SMC result
// byte. The driver does not guarantee an echoed key or a full-size
// output struct, so neither may be required.
bool mm_smc_response_ok(bool kern_success, uint8_t result_byte);

// NET_RT_IFLIST2 record validation (pure logic, unit-tested). The
// dump interleaves large RTM_IFINFO2 records with much smaller
// address/multicast records (ifa_msghdr/ifma_msghdr), which are
// skipped by msglen; only an IFINFO2 record must be large enough to
// hold if_msghdr2. A record whose msglen cannot advance within the
// buffer is malformed and fails the whole enumeration.
bool mm_network_record_is_valid(size_t remaining, size_t msglen,
                                bool is_ifinfo2, size_t ifinfo2_size);

// Top process CPU sampling is on-demand, with a minimum 5 s interval
// between attempts and at most 15 s of baseline continuity.
#define MM_TOP_PROCESS_INTERVAL_SECONDS 5.0
// Actual per-PID reads may be slightly closer than scan attempts because
// enumeration order/latency can vary. Validate the measured interval.
#define MM_TOP_PROCESS_MIN_DELTA_SECONDS 0.4
#define MM_TOP_PROCESS_MAX_DELTA_SECONDS 15.0

typedef struct {
    int32_t pid;
    uint64_t start_sec;
    uint64_t start_usec;
    uint64_t total_cpu_ticks;
    double sample_uptime; // midpoint of this PID's counter read
} MMProcCPUSample;

bool mm_top_process_attempt_due(bool full_mode, bool detail_visible,
                                double now, double last_attempt);
// True only for the same process with a valid, non-decreasing counter
// and timebase, using each PID's own measured interval. A measured 0%
// is valid (not a missing sample).
bool mm_proc_cpu_percent(const MMProcCPUSample *prev,
                         const MMProcCPUSample *curr,
                         uint32_t timebase_numer, uint32_t timebase_denom,
                         double *out_percent);

// Pure helper: insert a candidate process into a descending top-N list
// (ties broken by ascending PID). Non-finite or <= 0% entries are ignored.
void mm_top_processes_insert(MMTopProcess *list, int *count, int max_count,
                             int32_t pid, const char *name,
                             double cpu_percent);

// Pure helper: derive a display group name from an executable path
// (outermost `<App>.app` component when present, otherwise fallback_name or
// the path basename). Always NUL-terminates `out` when `out_cap > 0`.
void mm_process_group_name(const char *exec_path, const char *fallback_name,
                           char *out, size_t out_cap);

// Pure helper: aggregate a process's footprint into `groups` by group name,
// saturating footprintBytes, clamping processCount to INT32_MAX, and keeping
// the minimum PID per group. Invalid/empty/zero-byte entries are ignored.
void mm_top_mem_groups_add(MMTopMemProcess *groups, int *count, int max_groups,
                           int32_t pid, const char *group_name,
                           uint64_t footprint_bytes);

// Pure helper: insert a candidate group into a descending top-N memory
// list (ties broken by ascending PID). Zero-byte entries are ignored;
// process_count < 1 is clamped to 1.
void mm_top_mem_processes_insert_group(MMTopMemProcess *list, int *count,
                                       int max_count, int32_t pid,
                                       const char *name,
                                       uint64_t footprint_bytes,
                                       int32_t process_count);

// Pure helper: insert a single candidate process into a descending top-N
// memory list (ties broken by ascending PID). Zero-byte entries are ignored.
void mm_top_mem_processes_insert(MMTopMemProcess *list, int *count,
                                 int max_count, int32_t pid, const char *name,
                                 uint64_t footprint_bytes);

// Decode an AppleSMC payload by its fourcc data type ("flt ", "sp78"/"fpXY",
// "fpe2", "ui8 "). Unknown types and non-finite results are rejected.
bool mm_smc_decode_value(uint32_t data_type, const uint8_t *bytes, uint32_t size,
                         double *out_value);

#ifdef __cplusplus
}
#endif

#endif /* MM_SYSTEM_MONITOR_H */
