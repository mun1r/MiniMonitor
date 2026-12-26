#include "SystemMonitorInternal.h"

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

// Subsystem logger so Console.app can filter without text search.
os_log_t mm_log(void) {
    static os_log_t log = NULL;
    if (!log) log = os_log_create("com.local.MiniMonitor", "sampler");
    return log;
}

// Log availability transitions once per change, so a sensor that stops
// answering mid-run leaves a trace instead of silently vanishing from UI.
void mm_log_availability(bool *prev, bool now, const char *what) {
    if (*prev == now) return;
    *prev = now;
    os_log_info(mm_log(), "%{public}s %{public}s", what,
                now ? "available" : "unavailable");
}


bool mm_cfnumber_to_double(CFTypeRef ref, double *out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)ref, kCFNumberDoubleType, out);
}

bool mm_cfnumber_to_int64(CFTypeRef ref, int64_t *out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, out);
}

// Copy a CFString into a fixed buffer, truncating on a UTF-8 boundary and
// trimming surrounding spaces (registry model strings are space-padded).
// False (buffer emptied) for non-strings and empty/blank values.
bool mm_copy_cfstring(CFTypeRef ref, char *out, size_t cap) {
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

bool mm_cfstring_equals(CFTypeRef ref, CFStringRef expected) {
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



// MARK: - Lifecycle

MMSystemMonitor *mm_monitor_create(void) {
    MMSystemMonitor *m = (MMSystemMonitor *)calloc(1, sizeof(MMSystemMonitor));
    if (!m) return NULL;

    m->host_port = mach_host_self();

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
    // Force index->name revalidation on the first post-wake tick:
    // interfaces may have been replugged while asleep.
    for (int i = 0; i < m->net_iface_count; i++) {
        m->net_ifaces[i].name_checked_uptime = -1000.0;
    }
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
    mm_monitor_reset_histories(m);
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


// MARK: - Public Entry Points

// Shared light/full path: status refreshes and sensor cadence are separate.
static MMStatusRefresh mm_sample(MMSystemMonitor *m, bool force_sensors,
                                 bool push_history, bool full_mode,
                                 bool force_status, int thermal_state_raw,
                                 MMMonitorSnapshot *out_snap) {
    MMStatusRefresh refresh = {false, false};
    if (!m) return refresh;
    m->current_thermal_state = thermal_state_raw;
    double now = mm_uptime_seconds();
    bool missing_ipv4 = full_mode &&
        (strcmp(m->snap.netIPAddress, "-") == 0 ||
         (m->snap.wifiConnected && strcmp(m->snap.wifiIPAddress, "-") == 0));
    refresh = mm_status_refresh_due(full_mode, force_status, missing_ipv4,
                                    now - m->last_ip_uptime,
                                    now - m->last_disk_uptime);

    mm_update_cpu(m, push_history, now);
    mm_update_gpu(m, push_history);
    mm_update_memory(m, push_history);
    mm_update_network(m, refresh.networkAttempted, push_history, false, true, now);

    bool first_light = !full_mode && m->light_tick_count == 0;
    if (force_sensors || first_light ||
        (now - m->last_temp_uptime) >= (full_mode ? 4.0 : 6.0)) {
        mm_update_temperature(m);
        mm_update_fan(m);
        m->last_temp_uptime = now;
    }
    if (force_sensors || first_light ||
        (now - m->last_power_uptime) >= (full_mode ? 5.0 : 6.0)) {
        mm_update_power(m);
        m->last_power_uptime = now;
        if (push_history) mm_record_power_history(m);
    }
    if (refresh.diskAttempted) {
        mm_update_disk(m);
        m->last_disk_uptime = now;
    }
    if (!full_mode) m->light_tick_count++;
    if (out_snap) *out_snap = m->snap;
    return refresh;
}

void mm_monitor_sample_light(MMSystemMonitor *m, bool force_sensors,
                             int thermal_state_raw,
                             MMMonitorSnapshot *out_snap) {
    (void)mm_sample(m, force_sensors, true, false, false,
                    thermal_state_raw, out_snap);
}

MMStatusRefresh mm_monitor_sample_full(MMSystemMonitor *m, bool force_all,
                                       bool push_history, int thermal_state_raw,
                                       MMMonitorSnapshot *out_snap) {
    return mm_sample(m, force_all, push_history, true, force_all,
                     thermal_state_raw, out_snap);
}

MMStatusRefresh mm_monitor_sample_alerts(MMSystemMonitor *m,
                                         int thermal_state_raw,
                                         MMMonitorSnapshot *out_snap) {
    // Explicit status request: timer leeway must not cause a nominal
    // 30-second alert tick to miss the separate 30-second capacity throttle.
    return mm_sample(m, false, true, false, true, thermal_state_raw, out_snap);
}

void mm_monitor_sample_network_warmup(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    double now = mm_uptime_seconds();
    // Update live net rate and overwrite the latest point in-place without adding extra points
    mm_update_network(m, false, false, true, false, now);
    if (out_snap) *out_snap = m->snap;
}

bool mm_monitor_sample_smart(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return false;
    double now = mm_uptime_seconds();
    // Throttle by attempt, including failure.
    bool attempted = (now - m->last_smart_uptime) >= 60.0;
    if (attempted) {
        mm_update_disk_smart(m);
        m->last_smart_uptime = now;
    }
    if (out_snap) *out_snap = m->snap;
    return attempted;
}

bool mm_monitor_sample_disk_detail(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return false;
    mm_update_disk_io(m, mm_uptime_seconds());
    return mm_monitor_sample_smart(m, out_snap);
}

void mm_monitor_sample_disk_io(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    mm_update_disk_io(m, mm_uptime_seconds());
    if (out_snap) *out_snap = m->snap;
}
