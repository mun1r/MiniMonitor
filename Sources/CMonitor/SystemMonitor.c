#include "SystemMonitorInternal.h"

#include <dlfcn.h>
#include <libproc.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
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

// MARK: - Lifecycle

MMSystemMonitor *mm_monitor_create(void) {
    MMSystemMonitor *m = (MMSystemMonitor *)calloc(1, sizeof(MMSystemMonitor));
    if (!m) return NULL;

    m->host_port = mach_host_self();
    // Never guess a timebase for Mach absolute CPU counters.
    if (mach_timebase_info(&m->timebase) != KERN_SUCCESS) {
        m->timebase.numer = 0;
        m->timebase.denom = 0;
    }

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
    m->last_proc_attempt_uptime = -1.0;
    m->last_disk_uptime = -1000.0;
    m->last_smart_uptime = -1000.0;
    m->last_top_mem_uptime = -1000.0;
    m->last_ip_uptime = -1000.0;
    m->last_power_uptime = -1000.0;
    mm_setup_retry_state_init(&m->ioreport_setup_retry);
    mm_setup_retry_state_init(&m->smc_reopen_retry);
    m->current_thermal_state = -1;
    mm_network_state_init(&m->network_state);
    mm_interface_type_cache_init(&m->interface_type_cache);

    double setup_now = mm_uptime_seconds();
    if (!mm_open_smc(m)) {
        mm_setup_retry_record_failure(&m->smc_reopen_retry, setup_now);
    }
    mm_ensure_ioreport(m, setup_now);

    m->snap.diskIOUnavailableReason = MM_DISK_IO_REASON_ENUMERATION_FAILED;
    mm_disk_io_state_init(&m->disk_io_state);
    MMDiskDriverSample disk_samples[MM_MAX_DISK_DRIVERS];
    int disk_sample_count = 0;
    double disk_sample_uptime = 0.0;
    if (mm_read_disk_driver_samples(disk_samples, &disk_sample_count, &disk_sample_uptime)) {
        MMDiskIOResult disk_result;
        if (mm_disk_io_state_update(&m->disk_io_state, disk_samples,
                                    disk_sample_count, disk_sample_uptime,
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
    mm_monitor_set_system_detail_visible(m, false);
    if (m->smc_conn != 0) IOServiceClose(m->smc_conn);
    if (m->host_port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self_, m->host_port);
    mm_teardown_ioreport(m);
    if (m->ioreport_lib) dlclose(m->ioreport_lib);
    free(m->net_sysctl_buf);
    free(m);
}

void mm_monitor_reset_histories(MMSystemMonitor *m) {
    if (!m) return;
    m->snap.cpuHistoryCount = 0;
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

static void mm_clear_top_processes(MMSystemMonitor *m) {
    m->snap.topProcessesAvailable = false;
    m->snap.topProcessCount = 0;
}

void mm_monitor_set_system_detail_visible(MMSystemMonitor *m, bool visible) {
    if (!m || m->system_detail_visible == visible) return;
    m->system_detail_visible = visible;
    m->snap.cpuCoreCount = 0;
    m->snap.loadAvgAvailable = false;
    mm_clear_top_processes(m);
    m->prev_proc_count = 0;
    m->last_proc_attempt_uptime = -1.0;
    if (!visible) {
        free(m->prev_procs);
        free(m->curr_procs);
        free(m->proc_pids);
        m->prev_procs = NULL;
        m->curr_procs = NULL;
        m->proc_pids = NULL;
        m->prev_proc_cap = m->curr_proc_cap = m->proc_pid_cap = 0;
    }
}

bool mm_monitor_needs_net_warmup(const MMSystemMonitor *m) {
    if (!m) return false;
    double now = mm_uptime_seconds();
    return !m->network_state.has_rate_baseline ||
           m->last_net_uptime <= 0.0 || (now - m->last_net_uptime) > 6.0;
}

void mm_monitor_handle_wake(MMSystemMonitor *m) {
    if (!m) return;
    // CPU tick baseline must not mix pre/post-sleep intervals.
    if (m->prev_cpu_info) {
        vm_size_t sz = (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t);
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info, sz);
        m->prev_cpu_info = NULL;
        m->prev_cpu_info_count = 0;
    }
    m->snap.cpuAvailable = false;
    m->snap.cpuCoreCount = 0;
    m->last_cpu_uptime = -1000.0;
    mm_monitor_set_system_detail_visible(m, false);
    m->snap.topMemProcessesAvailable = false;
    m->snap.topMemProcessCount = 0;
    m->last_top_mem_uptime = -1000.0;

    // Network session segments survive sleep; rate continuity and
    // identity/IP/link state do not.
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

    // SMART and root-volume state are pre-sleep until re-read.
    mm_clear_smart_snapshot(m);
    m->last_smart_uptime = -1000.0;
    m->last_disk_uptime = -1000.0;
    m->snap.diskAvailable = false;
    m->snap.diskName[0] = '\0';
    m->snap.diskFormat[0] = '\0';
    m->snap.diskVolumeInternalKnown = false;
    m->snap.diskVolumeIsInternal = false;
    m->snap.diskPurgeableAvailable = false;

    mm_disk_io_state_invalidate_rate(&m->disk_io_state);
    m->snap.diskIORateAvailable = false;
    m->snap.diskIOUnavailableReason = MM_DISK_IO_REASON_BASELINE;

    mm_setup_retry_force_due(&m->smc_reopen_retry);
    m->smc_power_failures = 0;
    mm_interface_type_cache_invalidate(&m->interface_type_cache);
    for (int i = 0; i < m->net_iface_count; i++) {
        m->net_ifaces[i].name_checked_uptime = -1000.0;
    }
    m->last_ip_uptime = -1000.0;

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
    m->ioreport_sample_failures = 0;
    m->ioreport_wake_recovery_pending = true;
    mm_setup_retry_force_due(&m->ioreport_setup_retry);
    mm_monitor_reset_histories(m);
}

// MARK: - CPU (overall, per-core, load average)

static void mm_update_cpu(MMSystemMonitor *m, bool push_history, bool detail_visible) {
    // Load average (1m / 5m / 15m) is independent of CPU tick delta,
    // but only consumed by the CPU detail page.
    double la[3] = {0.0, 0.0, 0.0};
    if (detail_visible && getloadavg(la, 3) == 3 &&
        isfinite(la[0]) && isfinite(la[1]) && isfinite(la[2]) &&
        la[0] >= 0.0 && la[1] >= 0.0 && la[2] >= 0.0) {
        m->snap.loadAvgAvailable = true;
        m->snap.loadAvg[0] = la[0];
        m->snap.loadAvg[1] = la[1];
        m->snap.loadAvg[2] = la[2];
    } else {
        m->snap.loadAvgAvailable = false;
    }

    double now_uptime = mm_uptime_seconds();
    if (m->prev_cpu_info) {
        double elapsed = now_uptime - m->last_cpu_uptime;
        if (elapsed < 0.4) {
            if (push_history) {
                mm_history_push(m->snap.cpuHistory,
                                &m->snap.cpuHistoryCount, NAN);
            }
            return;
        }
    }

    natural_t num_cpus = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t num_info = 0;

    double read_begin = mm_uptime_seconds();
    if (host_processor_info(m->host_port, PROCESSOR_CPU_LOAD_INFO, &num_cpus, &info, &num_info) != KERN_SUCCESS || !info) {
        m->snap.cpuAvailable = false;
        m->snap.cpuCoreCount = 0;
        if (push_history) {
            mm_history_push(m->snap.cpuHistory, &m->snap.cpuHistoryCount, NAN);
        }
        return;
    }
    // The host counters were read inside the call, not at tick dispatch.
    double sampled = mm_sample_midpoint(read_begin, mm_uptime_seconds());
    if (m->prev_cpu_info && (!isfinite(sampled) || !isfinite(m->last_cpu_uptime) ||
                            sampled <= m->last_cpu_uptime ||
                            sampled - m->last_cpu_uptime > 15.0)) {
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info,
                      (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t));
        m->prev_cpu_info = NULL;
        m->prev_cpu_info_count = 0;
    }
    m->last_cpu_uptime = sampled;

    double total_user = 0.0, total_sys = 0.0, total_all = 0.0;
    int core_count = 0;
    bool core_data_available = true;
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
            double core_total = user + sys + nice + idle;
            total_user += user + nice;
            total_sys  += sys;
            total_all  += core_total;
            // Aggregate utilization always uses every core's same Mach
            // counters; only the per-core presentation is on demand.
            if (detail_visible && i < MM_MAX_CPU_CORES) {
                if (core_total > 0.0) {
                    m->snap.cpuCoreUsage[i] =
                        mm_clamp(((user + sys + nice) / core_total) * 100.0, 0.0, 100.0);
                } else {
                    // The array has no per-core availability bit, so omit
                    // it rather than inventing 0% for a missing delta.
                    core_data_available = false;
                }
                core_count = i + 1;
            }
        }
        vm_size_t prev_sz = (vm_size_t)m->prev_cpu_info_count * sizeof(integer_t);
        vm_deallocate(mach_task_self_, (vm_address_t)m->prev_cpu_info, prev_sz);
    }

    m->prev_cpu_info = info;
    m->prev_cpu_info_count = num_info;

    m->snap.cpuAvailable = (total_all > 0.0);
    m->snap.cpuCoreCount = m->snap.cpuAvailable && core_data_available ? core_count : 0;
    m->snap.cpuUsage = m->snap.cpuAvailable
        ? mm_clamp(((total_user + total_sys) / total_all) * 100.0, 0.0, 100.0)
        : 0.0;
    if (push_history) {
        mm_history_push(m->snap.cpuHistory, &m->snap.cpuHistoryCount,
                        m->snap.cpuAvailable ? m->snap.cpuUsage : NAN);
    }
}

// MARK: - Top CPU Processes (CPU detail only)

#define MM_PROC_PID_LIMIT 8192
#define MM_PROC_PID_HEADROOM 64

static int mm_pid_cmp(const void *a, const void *b) {
    pid_t pa = *(const pid_t *)a;
    pid_t pb = *(const pid_t *)b;
    return (pa > pb) - (pa < pb);
}

// Reuse the PID list across attempts. If the list fills, retry with a larger
// bounded buffer; a potentially truncated list is not a complete sample.
static int mm_list_processes(MMSystemMonitor *m) {
    int capacity = m->proc_pid_cap;
    if (capacity == 0) {
        int estimate = proc_listallpids(NULL, 0);
        if (estimate <= 0 || estimate >= MM_PROC_PID_LIMIT) return 0;
        capacity = estimate <= MM_PROC_PID_LIMIT - MM_PROC_PID_HEADROOM
            ? estimate + MM_PROC_PID_HEADROOM : MM_PROC_PID_LIMIT;
    }

    for (;;) {
        if (capacity > m->proc_pid_cap) {
            pid_t *pids = realloc(m->proc_pids, (size_t)capacity * sizeof(*pids));
            if (!pids) return 0;
            m->proc_pids = pids;
            m->proc_pid_cap = capacity;
        }
        int count = proc_listallpids(m->proc_pids, capacity * (int)sizeof(pid_t));
        if (count <= 0) return 0;
        if (count < capacity) return count;
        if (capacity == MM_PROC_PID_LIMIT) return 0;
        capacity = capacity <= MM_PROC_PID_LIMIT / 2
            ? capacity * 2 : MM_PROC_PID_LIMIT;
    }
}

static void mm_update_top_processes(MMSystemMonitor *m, double now_uptime) {
    if (!mm_top_process_attempt_due(true, m->system_detail_visible, now_uptime,
                                    m->last_proc_attempt_uptime)) return;
    m->last_proc_attempt_uptime = now_uptime;
    mm_clear_top_processes(m);
    if (!m->timebase.numer || !m->timebase.denom) {
        m->prev_proc_count = 0;
        return;
    }

    int num_pids = mm_list_processes(m);
    if (num_pids <= 0) {
        m->prev_proc_count = 0;
        return;
    }
    if (num_pids > m->curr_proc_cap) {
        // Reserve the PID-buffer capacity to avoid reallocating as processes
        // come and go. Current and previous buffers swap after each scan.
        MMProcCPUSample *samples = realloc(
            m->curr_procs, (size_t)m->proc_pid_cap * sizeof(*samples));
        if (!samples) {
            m->prev_proc_count = 0;
            return;
        }
        m->curr_procs = samples;
        m->curr_proc_cap = m->proc_pid_cap;
    }

    // Sort compact PID keys rather than the larger process samples. Both
    // sample sets are then PID-ordered; one linear merge finds counterparts.
    qsort(m->proc_pids, (size_t)num_pids, sizeof(pid_t), mm_pid_cmp);
    MMTopProcess top[MM_MAX_TOP_PROCESSES];
    int top_count = 0;
    int curr_count = 0;
    int prev_index = 0;
    bool comparable = false;

    for (int i = 0; i < num_pids; i++) {
        pid_t pid = m->proc_pids[i];
        if (pid <= 0 || (i > 0 && pid == m->proc_pids[i - 1])) continue;
        // The combined query provides both task counters and the process
        // start time (PID reuse check), plus its name in the same read.
        struct proc_taskallinfo ai;
        // The kernel reads counters at some instant inside this call.
        // Bracket it with monotonic uptime reads instead of assuming every
        // process was measured at the start of the enumeration.
        double read_begin = mm_uptime_seconds();
        int ret = proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &ai, (int)sizeof(ai));
        double sample_uptime = mm_sample_midpoint(read_begin, mm_uptime_seconds());
        if (!isfinite(sample_uptime) ||
            ret != (int)sizeof(ai) || ai.pbsd.pbi_pid != (uint32_t)pid ||
            !ai.pbsd.pbi_start_tvsec || ai.pbsd.pbi_start_tvusec >= 1000000 ||
            ai.ptinfo.pti_total_user > UINT64_MAX - ai.ptinfo.pti_total_system) {
            continue;
        }

        MMProcCPUSample *curr = &m->curr_procs[curr_count++];
        *curr = (MMProcCPUSample){
            .pid = (int32_t)pid,
            .start_sec = ai.pbsd.pbi_start_tvsec,
            .start_usec = ai.pbsd.pbi_start_tvusec,
            .total_cpu_ticks = ai.ptinfo.pti_total_user + ai.ptinfo.pti_total_system,
            .sample_uptime = sample_uptime
        };
        while (prev_index < m->prev_proc_count &&
               m->prev_procs[prev_index].pid < curr->pid) {
            prev_index++;
        }
        double pct;
        if (prev_index >= m->prev_proc_count ||
            !mm_proc_cpu_percent(&m->prev_procs[prev_index], curr,
                                 m->timebase.numer, m->timebase.denom, &pct)) {
            continue;
        }
        comparable = true;
        if (pct < 0.1) continue;
        if (top_count == MM_MAX_TOP_PROCESSES &&
            (pct < top[top_count - 1].cpuPercent ||
             (pct == top[top_count - 1].cpuPercent && pid > top[top_count - 1].pid))) {
            continue;
        }

        // Only copy a name for a likely top-N candidate, never a separate
        // proc_name() syscall. Use the real PID if both names are empty.
        const char *source = ai.pbsd.pbi_name[0] ? ai.pbsd.pbi_name : ai.pbsd.pbi_comm;
        size_t source_cap = ai.pbsd.pbi_name[0]
            ? sizeof(ai.pbsd.pbi_name) : sizeof(ai.pbsd.pbi_comm);
        char name[sizeof(ai.pbsd.pbi_name) + 1];
        size_t len = strnlen(source, source_cap);
        if (len > sizeof(name) - 1) len = sizeof(name) - 1;
        if (len > 0) {
            memcpy(name, source, len);
            name[len] = '\0';
        } else {
            snprintf(name, sizeof(name), "PID %d", (int)pid);
        }
        mm_top_processes_insert(top, &top_count, MM_MAX_TOP_PROCESSES,
                                curr->pid, name, pct);
    }

    MMProcCPUSample *old_prev = m->prev_procs;
    int old_prev_cap = m->prev_proc_cap;
    m->prev_procs = m->curr_procs;
    m->prev_proc_cap = m->curr_proc_cap;
    m->curr_procs = old_prev;
    m->curr_proc_cap = old_prev_cap;
    m->prev_proc_count = curr_count;
    // A valid 0%-only sample may have an empty list. A failed/first scan,
    // or a scan with no matching process identity, is unavailable instead.
    if (comparable) {
        for (int i = 0; i < top_count; i++) {
            size_t cur_len = strnlen(top[i].name, sizeof(top[i].name));
            if (cur_len >= sizeof(((struct proc_taskallinfo *)0)->pbsd.pbi_name) - 1) {
                char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
                int pathlen = proc_pidpath(top[i].pid, pathbuf, sizeof(pathbuf));
                if (pathlen > 0) {
                    const char *slash = strrchr(pathbuf, '/');
                    const char *base = slash ? slash + 1 : pathbuf;
                    size_t base_len = strlen(base);
                    if (base_len > 0) {
                        if (base_len > sizeof(top[i].name) - 1) {
                            base_len = sizeof(top[i].name) - 1;
                        }
                        memcpy(top[i].name, base, base_len);
                        top[i].name[base_len] = '\0';
                    }
                }
            }
        }
        m->snap.topProcessesAvailable = true;
        m->snap.topProcessCount = top_count;
        for (int i = 0; i < top_count; i++) m->snap.topProcesses[i] = top[i];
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

    if (!full_mode) mm_monitor_set_system_detail_visible(m, false);
    bool detail_visible = full_mode && m->system_detail_visible;
    mm_update_cpu(m, push_history, detail_visible);
    mm_update_memory(m, push_history);
    mm_update_network(m, refresh.networkAttempted, push_history, false, true);

    bool first_light = !full_mode && m->light_tick_count == 0;
    now = mm_uptime_seconds();
    if (force_sensors || first_light ||
        (now - m->last_power_uptime) >= (full_mode ? 5.0 : 6.0)) {
        mm_update_power(m);
        m->last_power_uptime = now;
        if (push_history) mm_record_power_history(m);
    }
    if (refresh.diskAttempted) {
        m->last_disk_uptime = mm_uptime_seconds();
        mm_update_disk(m);
    }
    // Process enumeration can be relatively expensive. Keep it after the
    // primary sensor reads so variable scan time does not skew their timing.
    if (detail_visible) mm_update_top_processes(m, mm_uptime_seconds());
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
    return mm_sample(m, false, true, false, true, thermal_state_raw, out_snap);
}

void mm_monitor_sample_network_warmup(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return;
    mm_update_network(m, false, false, true, false);
    if (out_snap) *out_snap = m->snap;
}

bool mm_monitor_sample_smart(MMSystemMonitor *m, MMMonitorSnapshot *out_snap) {
    if (!m) return false;
    double now = mm_uptime_seconds();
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
    mm_update_disk_io(m);
    mm_update_external_volumes(m);
    return mm_monitor_sample_smart(m, out_snap);
}

static void mm_resolve_process_name(int32_t pid, char *out, size_t out_cap) {
    if (!out || out_cap == 0) return;
    out[0] = '\0';

    struct proc_bsdinfo bsd;
    memset(&bsd, 0, sizeof(bsd));
    size_t len = 0;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) == (int)sizeof(bsd)) {
        const char *source = bsd.pbi_name[0] ? bsd.pbi_name : bsd.pbi_comm;
        size_t source_cap = bsd.pbi_name[0]
            ? sizeof(bsd.pbi_name) : sizeof(bsd.pbi_comm);
        len = strnlen(source, source_cap);
        if (len > out_cap - 1) len = out_cap - 1;
        if (len > 0) {
            memcpy(out, source, len);
            out[len] = '\0';
        }
    }

    if (len == 0 || len >= sizeof(bsd.pbi_name) - 1) {
        char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
        int pathlen = proc_pidpath(pid, pathbuf, sizeof(pathbuf));
        if (pathlen > 0) {
            const char *slash = strrchr(pathbuf, '/');
            const char *base = slash ? slash + 1 : pathbuf;
            size_t base_len = strlen(base);
            if (base_len > 0) {
                if (base_len > out_cap - 1) base_len = out_cap - 1;
                memcpy(out, base, base_len);
                out[base_len] = '\0';
                return;
            }
        }
    }

    if (out[0] == '\0') {
        snprintf(out, out_cap, "PID %d", (int)pid);
    }
}

void mm_monitor_sample_memory_processes(MMSystemMonitor *m, bool force,
                                        MMMonitorSnapshot *out_snap) {
    if (!m) return;
    double now = mm_uptime_seconds();
    if (!force && m->snap.topMemProcessesAvailable &&
        (now - m->last_top_mem_uptime) < 5.0) {
        if (out_snap) *out_snap = m->snap;
        return;
    }

    int estimate = proc_listallpids(NULL, 0);
    if (estimate <= 0 || estimate >= MM_PROC_PID_LIMIT) {
        m->snap.topMemProcessesAvailable = false;
        m->snap.topMemProcessCount = 0;
        if (out_snap) *out_snap = m->snap;
        return;
    }

    int capacity = estimate <= MM_PROC_PID_LIMIT - MM_PROC_PID_HEADROOM
        ? estimate + MM_PROC_PID_HEADROOM : MM_PROC_PID_LIMIT;
    pid_t *pids = NULL;
    int num_pids = 0;
    for (;;) {
        pid_t *grown = (pid_t *)realloc(pids, (size_t)capacity * sizeof(*grown));
        if (!grown) {
            free(pids);
            m->snap.topMemProcessesAvailable = false;
            m->snap.topMemProcessCount = 0;
            if (out_snap) *out_snap = m->snap;
            return;
        }
        pids = grown;
        int count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
        if (count <= 0) {
            free(pids);
            m->snap.topMemProcessesAvailable = false;
            m->snap.topMemProcessCount = 0;
            if (out_snap) *out_snap = m->snap;
            return;
        }
        if (count < capacity) {
            num_pids = count;
            break;
        }
        if (capacity == MM_PROC_PID_LIMIT) {
            free(pids);
            m->snap.topMemProcessesAvailable = false;
            m->snap.topMemProcessCount = 0;
            if (out_snap) *out_snap = m->snap;
            return;
        }
        capacity = capacity <= MM_PROC_PID_LIMIT / 2
            ? capacity * 2 : MM_PROC_PID_LIMIT;
    }

    MMTopMemProcess *groups = (MMTopMemProcess *)calloc((size_t)num_pids, sizeof(*groups));
    if (!groups) {
        free(pids);
        m->snap.topMemProcessesAvailable = false;
        m->snap.topMemProcessCount = 0;
        if (out_snap) *out_snap = m->snap;
        return;
    }
    int group_count = 0;
    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    char group_name[sizeof(groups[0].name)];

    for (int i = 0; i < num_pids; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        struct rusage_info_v4 ri;
        memset(&ri, 0, sizeof(ri));
        if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) {
            continue;
        }
        uint64_t fp = ri.ri_phys_footprint;
        if (fp == 0) continue;

        pathbuf[0] = '\0';
        int pathlen = proc_pidpath(pid, pathbuf, sizeof(pathbuf));
        mm_process_group_name(pathlen > 0 ? pathbuf : NULL, NULL,
                              group_name, sizeof(group_name));
        if (group_name[0] == '\0') {
            mm_resolve_process_name((int32_t)pid, group_name, sizeof(group_name));
        }
        mm_top_mem_groups_add(groups, &group_count, num_pids,
                              (int32_t)pid, group_name, fp);
    }
    free(pids);

    MMTopMemProcess top[MM_MAX_TOP_MEM_PROCESSES];
    memset(top, 0, sizeof(top));
    int top_count = 0;
    for (int i = 0; i < group_count; i++) {
        mm_top_mem_processes_insert_group(top, &top_count, MM_MAX_TOP_MEM_PROCESSES,
                                          groups[i].pid, groups[i].name,
                                          groups[i].footprintBytes,
                                          groups[i].processCount);
    }
    free(groups);

    m->snap.topMemProcessesAvailable = true;
    m->snap.topMemProcessCount = top_count;
    memset(m->snap.topMemProcesses, 0, sizeof(m->snap.topMemProcesses));
    for (int i = 0; i < top_count; i++) {
        m->snap.topMemProcesses[i] = top[i];
    }
    m->last_top_mem_uptime = now;
    if (out_snap) *out_snap = m->snap;
}
