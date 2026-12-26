#include "../SystemMonitor.h"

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

static void assert_temp_invariants(MMTempReading t) {
    if (t.available) {
        assert(isfinite(t.celsius));
        assert(isfinite(t.rawCelsius));
        assert(t.celsius >= 10.0 && t.celsius <= 125.0);
        assert(t.validCount > 0);
    }
}

static void assert_snapshot_invariants(const MMMonitorSnapshot *s) {
    assert(s->cpuHistoryCount >= 0 && s->cpuHistoryCount <= MM_HISTORY_LEN);
    assert(s->gpuHistoryCount >= 0 && s->gpuHistoryCount <= MM_HISTORY_LEN);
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
    }
    if (s->gpuAvailable) {
        assert(isfinite(s->gpuUsage));
        assert(s->gpuUsage >= 0.0 && s->gpuUsage <= 100.0);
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
    if (s->hasFan) {
        assert(isfinite(s->fanRPM) && s->fanRPM >= 0.0);
    }

    assert_temp_invariants(s->pCoreHotspot);
    assert_temp_invariants(s->pCoreRepresentative);
    assert_temp_invariants(s->eCoreHotspot);
    assert_temp_invariants(s->eCoreRepresentative);
    assert_temp_invariants(s->gpuHotspot);
    assert_temp_invariants(s->gpuRepresentative);
    assert_temp_invariants(s->socDie);
    assert_temp_invariants(s->pmu2Die);
    assert_temp_invariants(s->ssdTemp);
}

int main(void) {
    // NULL-safety contracts on lifecycle entry points.
    mm_monitor_destroy(NULL);
    mm_monitor_reset_histories(NULL);
    mm_monitor_handle_wake(NULL);
    assert(!mm_monitor_needs_net_warmup(NULL));

    MMSystemMonitor *m = mm_monitor_create();
    assert(m != NULL);
    assert(mm_monitor_needs_net_warmup(m));

    // Wi-Fi recorder with NULL/empty and populated interface strings.
    mm_monitor_record_wifi(m, false, false, 0, 0, 0.0, NULL);
    mm_monitor_record_wifi(m, true, true, -55, -90, 866.0, "en0");

    MMMonitorSnapshot snap;
    memset(&snap, 0, sizeof(snap));

    // Sample 1: primes CPU/network baselines and captures memory/sensors.
    // Never require hardware/host readings to succeed (the sampler treats
    // transient host failures as honest unavailable); instead assert the
    // deterministic history-count and available-vs-finite contracts.
    mm_monitor_sample_light(m, true, 0, &snap);
    assert_snapshot_invariants(&snap);
    assert(!snap.cpuAvailable);
    assert(snap.cpuHistoryCount == 1);
    assert(isnan(snap.cpuHistory[0]));
    assert(snap.gpuHistoryCount == 1);
    assert(isfinite(snap.gpuHistory[0]) == snap.gpuAvailable);
    assert(snap.memHistoryCount == 1);
    assert(isfinite(snap.memHistory[0]) == snap.memoryAvailable);

    // Prime live disk I/O rate baseline before sleeping.
    mm_monitor_sample_disk_io(m, &snap);
    assert_snapshot_invariants(&snap);

    // Wait >0.4 s so the second sample exercises the real CPU/rate delta paths.
    sleep_ms(500);

    // Sample 2: full sample including disk volume, IP lookup, and CPU delta.
    MMStatusRefresh refresh = mm_monitor_sample_full(m, true, true, 0, &snap);
    assert(refresh.networkAttempted && refresh.diskAttempted);
    assert_snapshot_invariants(&snap);
    assert(snap.cpuHistoryCount == 2);
    assert(isfinite(snap.cpuHistory[1]) == snap.cpuAvailable);
    assert(snap.gpuHistoryCount == 2);
    assert(isfinite(snap.gpuHistory[1]) == snap.gpuAvailable);
    assert(snap.memHistoryCount == 2);
    assert(isfinite(snap.memHistory[1]) == snap.memoryAvailable);

    // Warmup & Disk detail (exercises IOBlockStorageDriver + NVMe SMART path).
    mm_monitor_sample_network_warmup(m, &snap);
    assert_snapshot_invariants(&snap);

    assert(mm_monitor_sample_disk_detail(m, &snap));
    assert_snapshot_invariants(&snap);
    assert(snap.hasSmart || snap.smartUnavailableReason != MM_SMART_REASON_NOT_CHECKED);
    int io_count = snap.diskIOHistoryCount;
    assert(!mm_monitor_sample_smart(m, &snap)); // throttled even after failure
    assert(snap.diskIOHistoryCount == io_count);

    // The explicit background status tick is independent of full-mode
    // throttles and advances the ordinary history exactly once.
    int cpu_count = snap.cpuHistoryCount;
    refresh = mm_monitor_sample_alerts(m, 0, &snap);
    assert(refresh.networkAttempted && refresh.diskAttempted);
    assert(snap.cpuHistoryCount == cpu_count + 1);
    assert(snap.diskIOHistoryCount == io_count);
    assert_snapshot_invariants(&snap);

    // Wake resets histories and invalidates baselines cleanly.
    mm_monitor_handle_wake(m);
    assert(mm_monitor_needs_net_warmup(m));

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
    assert(snap.gpuHistoryCount == 0);
    assert(snap.memHistoryCount == 0);
    assert(snap.netHistoryCount == 0);
    assert(snap.diskIOHistoryCount == 0);
    assert(snap.powerHistoryCount == 0);
    assert(snap.powerHistorySource == MM_POWER_SOURCE_NONE);

    mm_monitor_destroy(m);

    printf("macOS C sampler smoke test passed.\n");
    return 0;
}
