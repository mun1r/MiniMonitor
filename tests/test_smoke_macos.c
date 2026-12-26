#include "SystemMonitor.h"

#ifdef NDEBUG
#error "test_smoke_macos.c must be compiled without NDEBUG; assert() would be a no-op"
#endif
#include <assert.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static void sleep_ms(long ms) {
    struct timespec req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (ms % 1000) * 1000000L;
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {
    }
}

static void assert_nul_terminated(const char *buf, size_t size) {
    assert(memchr(buf, '\0', size) != NULL);
}

static void assert_snapshot_invariants(const MMMonitorSnapshot *s) {
    assert(s->cpuHistoryCount >= 0 && s->cpuHistoryCount <= MM_HISTORY_LEN);
    assert(s->cpuCoreCount >= 0 && s->cpuCoreCount <= MM_MAX_CPU_CORES);
    assert(s->topProcessCount >= 0 && s->topProcessCount <= MM_MAX_TOP_PROCESSES);
    assert(s->memHistoryCount >= 0 && s->memHistoryCount <= MM_HISTORY_LEN);
    assert(s->netHistoryCount >= 0 && s->netHistoryCount <= MM_HISTORY_LEN);
    assert(s->diskIOHistoryCount >= 0 && s->diskIOHistoryCount <= MM_HISTORY_LEN);
    assert(s->powerHistoryCount >= 0 && s->powerHistoryCount <= MM_HISTORY_LEN);

    assert_nul_terminated(s->netInterface, sizeof(s->netInterface));
    assert_nul_terminated(s->netIPAddress, sizeof(s->netIPAddress));
    assert_nul_terminated(s->ethInterface, sizeof(s->ethInterface));
    assert_nul_terminated(s->ethIPAddress, sizeof(s->ethIPAddress));
    assert_nul_terminated(s->wifiInterface, sizeof(s->wifiInterface));
    assert_nul_terminated(s->wifiIPAddress, sizeof(s->wifiIPAddress));
    assert_nul_terminated(s->diskName, sizeof(s->diskName));
    assert_nul_terminated(s->diskFormat, sizeof(s->diskFormat));
    assert_nul_terminated(s->smartModel, sizeof(s->smartModel));

    if (s->cpuAvailable) {
        assert(isfinite(s->cpuUsage));
        assert(s->cpuUsage >= 0.0 && s->cpuUsage <= 100.0);
        for (int i = 0; i < s->cpuCoreCount; i++) {
            assert(isfinite(s->cpuCoreUsage[i]));
            assert(s->cpuCoreUsage[i] >= 0.0 && s->cpuCoreUsage[i] <= 100.0);
        }
    }
    if (s->loadAvgAvailable) {
        for (int i = 0; i < 3; i++) {
            assert(isfinite(s->loadAvg[i]) && s->loadAvg[i] >= 0.0);
        }
    }
    if (!s->topProcessesAvailable) assert(s->topProcessCount == 0);
    if (s->topProcessesAvailable) {
        for (int i = 0; i < s->topProcessCount; i++) {
            assert(s->topProcesses[i].pid > 0);
            assert_nul_terminated(s->topProcesses[i].name,
                                  sizeof(s->topProcesses[i].name));
            assert(isfinite(s->topProcesses[i].cpuPercent) &&
                   s->topProcesses[i].cpuPercent > 0.0);
        }
    }
    if (s->memoryAvailable) {
        assert(isfinite(s->memoryTotalGB) && s->memoryTotalGB > 0.0);
        assert(isfinite(s->memoryUsedGB) && s->memoryUsedGB >= 0.0);
        assert(isfinite(s->memoryPercent));
        assert(s->memoryPercent >= 0.0 && s->memoryPercent <= 100.0);
    }
    if (s->diskAvailable) {
        assert(isfinite(s->diskTotalGB) && s->diskTotalGB > 0.0);
        assert(isfinite(s->diskUsedGB) && s->diskUsedGB >= 0.0);
        assert(isfinite(s->diskFreeGB) && s->diskFreeGB >= 0.0);
        assert(isfinite(s->diskPercent));
        assert(s->diskPercent >= 0.0 && s->diskPercent <= 100.0);
    }
    if (s->networkRateAvailable) {
        assert(isfinite(s->netInBps) && s->netInBps >= 0.0);
        assert(isfinite(s->netOutBps) && s->netOutBps >= 0.0);
    }
    if (s->diskIORateAvailable) {
        assert(isfinite(s->diskReadBps) && s->diskReadBps >= 0.0);
        assert(isfinite(s->diskWriteBps) && s->diskWriteBps >= 0.0);
    }
    if (s->hasSmcSystemPower) {
        assert(isfinite(s->smcSystemPowerW) && s->smcSystemPowerW >= 0.0);
    }
    if (s->hasSoCPackagePower) {
        assert(isfinite(s->socPackagePowerW) && s->socPackagePowerW >= 0.0);
    }
    if (s->hasAdapterPower) {
        assert(isfinite(s->adapterPowerW) && s->adapterPowerW >= 0.0);
    }
}

int main(void) {
    // NULL-safety contracts on lifecycle entry points.
    mm_monitor_destroy(NULL);
    mm_monitor_reset_histories(NULL);
    mm_monitor_handle_wake(NULL);
    mm_monitor_set_system_detail_visible(NULL, true);
    assert(!mm_monitor_needs_net_warmup(NULL));

    MMSystemMonitor *m = mm_monitor_create();
    assert(m != NULL);
    assert(mm_monitor_needs_net_warmup(m));

    // Wi-Fi recorder with NULL/empty and populated interface strings.
    mm_monitor_record_wifi(m, false, false, 0, 0, 0.0, NULL);
    mm_monitor_record_wifi(m, true, true, -55, -90, 866.0, "en0");

    MMMonitorSnapshot snap;
    memset(&snap, 0, sizeof(snap));

    // Sample 1: primes CPU/network baselines and captures memory/power.
    mm_monitor_sample_light(m, true, 0, &snap);
    assert_snapshot_invariants(&snap);
    assert(!snap.cpuAvailable);
    assert(snap.cpuHistoryCount == 1);
    assert(isnan(snap.cpuHistory[0]));
    assert(snap.memHistoryCount == 1);
    assert(isfinite(snap.memHistory[0]) == snap.memoryAvailable);

    // Wait >0.4 s so the second sample exercises the real CPU/rate delta paths.
    sleep_ms(500);

    // Sample 2: full overview with disk volume, IP lookup and CPU delta;
    // no per-core/load or process enumeration unless explicitly opted in.
    MMStatusRefresh refresh = mm_monitor_sample_full(m, true, true, 0, &snap);
    assert(refresh.networkAttempted && refresh.diskAttempted);
    assert_snapshot_invariants(&snap);
    assert(snap.cpuHistoryCount == 2);
    assert(isfinite(snap.cpuHistory[1]) == snap.cpuAvailable);
    assert(snap.memHistoryCount == 2);
    assert(isfinite(snap.memHistory[1]) == snap.memoryAvailable);
    assert(snap.cpuCoreCount == 0 && !snap.loadAvgAvailable);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);

    // Warmup & Disk detail (exercises IOBlockStorageDriver + NVMe SMART path).
    mm_monitor_sample_network_warmup(m, &snap);
    assert_snapshot_invariants(&snap);

    assert(mm_monitor_sample_disk_detail(m, &snap));
    assert_snapshot_invariants(&snap);
    assert(snap.hasSmart || snap.smartUnavailableReason != MM_SMART_REASON_NOT_CHECKED);
    int io_count = snap.diskIOHistoryCount;
    assert(!mm_monitor_sample_smart(m, &snap)); // throttled even after failure
    assert(snap.diskIOHistoryCount == io_count);

    // Opt in to CPU detail; its first process scan only primes a baseline.
    mm_monitor_set_system_detail_visible(m, true);
    mm_monitor_sample_full(m, false, false, 0, &snap);
    assert_snapshot_invariants(&snap);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);

    // Second >=5 s process attempt exercises top-process delta and live
    // disk I/O rate paths. Cadence boundaries are unit-tested independently.
    sleep_ms(5100);

    refresh = mm_monitor_sample_full(m, false, true, 0, &snap);
    assert(!refresh.diskAttempted);
    assert_snapshot_invariants(&snap);
    assert(snap.topProcessesAvailable);
    assert(snap.cpuHistoryCount == 3);
    assert(isfinite(snap.cpuHistory[2]) == snap.cpuAvailable);
    assert(snap.memHistoryCount == 3);
    assert(isfinite(snap.memHistory[2]) == snap.memoryAvailable);

    assert(!mm_monitor_sample_disk_detail(m, &snap)); // SMART throttled for 60 s
    assert_snapshot_invariants(&snap);
    assert(snap.diskIOHistoryCount == io_count + 1);
    io_count = snap.diskIOHistoryCount;

    // Exiting CPU detail clears cached data before even a non-CPU path
    // can return the snapshot. Re-entering starts a fresh process baseline.
    mm_monitor_set_system_detail_visible(m, false);
    mm_monitor_sample_network_warmup(m, &snap);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);
    assert(snap.cpuCoreCount == 0 && !snap.loadAvgAvailable);
    mm_monitor_set_system_detail_visible(m, true);
    mm_monitor_sample_full(m, false, false, 0, &snap);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);

    // The explicit background status tick is independent of full-mode
    // throttles and advances the ordinary history exactly once.
    int cpu_count = snap.cpuHistoryCount;
    refresh = mm_monitor_sample_alerts(m, 0, &snap);
    assert(refresh.networkAttempted && refresh.diskAttempted);
    assert(snap.cpuHistoryCount == cpu_count + 1);
    assert(snap.diskIOHistoryCount == io_count);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);
    assert(snap.cpuCoreCount == 0 && !snap.loadAvgAvailable);
    assert_snapshot_invariants(&snap);

    // Full sampling without a fresh detail opt-in stays hidden.
    mm_monitor_sample_full(m, false, false, 0, &snap);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);
    assert(snap.cpuCoreCount == 0 && !snap.loadAvgAvailable);
    mm_monitor_set_system_detail_visible(m, true);
    mm_monitor_sample_full(m, false, false, 0, &snap);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);

    // Wake resets histories and invalidates baselines cleanly.
    mm_monitor_handle_wake(m);
    assert(mm_monitor_needs_net_warmup(m));
    mm_monitor_sample_network_warmup(m, &snap);
    assert(!snap.topProcessesAvailable && snap.topProcessCount == 0);
    assert(snap.cpuCoreCount == 0 && !snap.loadAvgAvailable);

    mm_monitor_sample_light(m, true, 0, &snap);
    assert_snapshot_invariants(&snap);
    assert(!snap.cpuAvailable);
    assert(snap.cpuHistoryCount == 1);
    assert(isnan(snap.cpuHistory[0]));
    assert(snap.memHistoryCount == 1);
    assert(isfinite(snap.memHistory[0]) == snap.memoryAvailable);

    // Explicit reset clears all history counts without pushing new points.
    mm_monitor_reset_histories(m);
    mm_monitor_sample_full(m, false, false, 0, &snap);
    assert_snapshot_invariants(&snap);
    assert(snap.cpuHistoryCount == 0);
    assert(snap.memHistoryCount == 0);
    assert(snap.netHistoryCount == 0);
    assert(snap.diskIOHistoryCount == 0);
    assert(snap.powerHistoryCount == 0);
    assert(snap.powerHistorySource == MM_POWER_SOURCE_NONE);

    // On-demand top memory processes sampler (physical footprint).
    mm_monitor_sample_memory_processes(m, true, &snap);
    assert_snapshot_invariants(&snap);
    assert(snap.topMemProcessCount >= 0 &&
           snap.topMemProcessCount <= MM_MAX_TOP_MEM_PROCESSES);
    if (!snap.topMemProcessesAvailable) assert(snap.topMemProcessCount == 0);
    if (snap.topMemProcessesAvailable) {
        for (int i = 0; i < snap.topMemProcessCount; i++) {
            assert(snap.topMemProcesses[i].pid > 0);
            assert_nul_terminated(snap.topMemProcesses[i].name,
                                  sizeof(snap.topMemProcesses[i].name));
            assert(snap.topMemProcesses[i].footprintBytes > 0);
            assert(snap.topMemProcesses[i].processCount >= 1);
        }
    }

    mm_monitor_destroy(m);

    printf("macOS C sampler smoke test passed.\n");
    return 0;
}
