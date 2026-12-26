#!/usr/bin/env python3
"""MiniMonitor M4 A/B benchmark (macOS 27, arm64; Python 3.9+).

Run from a GUI Terminal, with MiniMonitor quit:
    python3 benchmark_minimonitor_m4.py --repo ~/MiniMonitor

Uses temporary detached git worktrees. No sudo, installs, script-written
preferences, checkout of your current branch, or killing other applications.
Optional alerts mode requires pre-authorized notifications and manual verification.
Resource and paired sensor phases are separate. Optional CPU and Metal GPU
workloads run only during bounded warm-up/measurement windows. Stop with
Ctrl-C if needed; no sudo, memory pressure, disk fill, or thermal targets.
CPU counters are converted from Mach ticks to nanoseconds; metadata records
the timebase. Older results without cpu_timebase mislabeled raw ticks as ns:
multiply absolute CPU percentages by the measured numer/denom on that Mac.
Relative CPU reductions on the same machine are unaffected.
"""
import argparse
import csv
import json
import math
import os
import pathlib
import platform
import queue
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone

BEFORE = "5d92e09ab11429e5034faac04a19572becff3a16"
AFTER = "48760709b636e5df69c4519970054f7b0a0e94f5"
SOURCES = ("SystemMonitor.c", "MonitorThermal.c", "MonitorPower.c",
           "MonitorDisk.c", "MonitorNetwork.c", "CoreHelpers.c")
MIB = 1024 * 1024
RESOURCE_C = r"""
#include <libproc.h>
#include <mach/mach_time.h>
#include <mach/mach.h>
#include <sys/resource.h>
#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
// XNU task CPU counters use Mach absolute time units, not nanoseconds.
// Widen before the addition and multiplication to prevent overflow.
static int ticks_to_ns(uint64_t user, uint64_t system, uint32_t numer,
                       uint32_t denom, uint64_t *ns) {
    if (!numer || !denom) return 0;
    __uint128_t value = ((__uint128_t)user + system) * numer / denom;
    if (value > UINT64_MAX) return 0;
    *ns = (uint64_t)value;
    return 1;
}
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    mach_timebase_info_data_t tb = {0};
    if (mach_timebase_info(&tb) != 0 || !tb.numer || !tb.denom) {
        fprintf(stderr, "mach_timebase_info failed\n"); return 1;
    }
    if (strcmp(argv[1], "--timebase") == 0) {
        printf("%" PRIu32 ",%" PRIu32 "\n", tb.numer, tb.denom);
        return 0;
    }
    if (strcmp(argv[1], "--self-test") == 0) {
        uint64_t ns = 0;
        if (!ticks_to_ns(20000000, 4000000, 125, 3, &ns) || ns != 1000000000 ||
            !ticks_to_ns(20, 4, 1, 1, &ns) || ns != 24 ||
            !ticks_to_ns(10, 0, 125, 3, &ns) || ns != 416 ||
            ticks_to_ns(1, 1, 1, 0, &ns) ||
            ticks_to_ns(1, 1, 0, 1, &ns) ||
            ticks_to_ns(UINT64_MAX, 1, 1, 1, &ns)) {
            fprintf(stderr, "CPU time conversion self-test failed\n"); return 1;
        }
        puts("PASS: Mach CPU time conversion");
        return 0;
    }
    struct rusage_info_v2 r;
    memset(&r, 0, sizeof(r));
    if (proc_pid_rusage(atoi(argv[1]), RUSAGE_INFO_V2, (rusage_info_t *)&r) != 0) {
        perror("proc_pid_rusage"); return 1;
    }
    uint64_t cpu_ns;
    if (!ticks_to_ns(r.ri_user_time, r.ri_system_time, tb.numer, tb.denom, &cpu_ns)) {
        fprintf(stderr, "Invalid process CPU time\n"); return 1;
    }
    printf("%" PRIu64 ",%" PRIu64 ",%" PRIu64, cpu_ns,
           (uint64_t)r.ri_resident_size, (uint64_t)r.ri_phys_footprint);
    // Record independent host CPU load for each app resource interval.
    host_cpu_load_info_data_t host_cpu;
    mach_msg_type_number_t n = HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t status = host_statistics(host, HOST_CPU_LOAD_INFO,
                                           (host_info_t)&host_cpu, &n);
    if (host != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), host);
    if (status == KERN_SUCCESS) {
        printf(",%" PRIu32 ",%" PRIu32 ",%" PRIu32 ",%" PRIu32 "\n",
               (uint32_t)host_cpu.cpu_ticks[CPU_STATE_USER],
               (uint32_t)host_cpu.cpu_ticks[CPU_STATE_SYSTEM],
               (uint32_t)host_cpu.cpu_ticks[CPU_STATE_IDLE],
               (uint32_t)host_cpu.cpu_ticks[CPU_STATE_NICE]);
    } else puts(",NA,NA,NA,NA");
    return 0;
}
"""
GPU_SWIFT = r'''
import Foundation
import Darwin
import Metal

// Bounded compute dispatches, with one command buffer in flight. No display,
// network, or persistent files. Output is retained by the Python harness.
func say(_ value: String) {
    FileHandle.standardOutput.write(Data((value + "\n").utf8))
}
func run() throws {
    guard CommandLine.arguments.count == 3,
          let parent = Int32(CommandLine.arguments[1]),
          let limit = Double(CommandLine.arguments[2]), limit.isFinite, limit > 0,
          getppid() == parent else {
        throw NSError(domain: "Metal workload: invalid parent or timeout", code: 6)
    }
    let deadline = ProcessInfo.processInfo.systemUptime + limit
    guard let gpu = MTLCreateSystemDefaultDevice(),
          let queue = gpu.makeCommandQueue() else {
        throw NSError(domain: "Metal workload: no GPU/queue", code: 1)
    }
    let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void stress(device float4 *out [[buffer(0)]],
                       uint id [[thread_position_in_grid]]) {
        float seed = float(id & 1023u) * 0.00017f;
        float4 x = float4(seed + 0.1f, seed + 0.2f, seed + 0.3f, seed + 0.4f);
        for (uint j = 0; j < 512; ++j) {
            x = fma(x, float4(0.997f, 0.994f, 0.991f, 0.988f),
                    x.yzwx * 0.001f + float4(0.001f, 0.002f, 0.003f, 0.004f));
        }
        out[id] = x;
    }
    """
    let library = try gpu.makeLibrary(source: source, options: nil)
    guard let kernel = library.makeFunction(name: "stress") else {
        throw NSError(domain: "Metal workload: missing kernel", code: 2)
    }
    let pipeline = try gpu.makeComputePipelineState(function: kernel)
    let count = 1 << 20
    guard let buffer = gpu.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride,
                                      options: .storageModePrivate) else {
        throw NSError(domain: "Metal workload: buffer allocation failed", code: 3)
    }
    let group = min(128, pipeline.maxTotalThreadsPerThreadgroup)
    var ready = false
    var window = ProcessInfo.processInfo.systemUptime
    var batches = 0
    var timed = 0
    var gpuSeconds = 0.0
    while getppid() == parent && ProcessInfo.processInfo.systemUptime < deadline {
        try autoreleasepool {
            guard let command = queue.makeCommandBuffer(),
                  let encoder = command.makeComputeCommandEncoder() else {
                throw NSError(domain: "Metal workload: command allocation failed", code: 4)
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(buffer, offset: 0, index: 0)
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: group, height: 1, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else {
                throw command.error ?? NSError(domain: "Metal workload: dispatch failed", code: 5)
            }
            batches += 1
            let duration = command.gpuEndTime - command.gpuStartTime
            if command.gpuStartTime > 0, duration.isFinite, duration > 0 {
                gpuSeconds += duration
                timed += 1
            }
        }
        if !ready {
            say("READY")
            ready = true
            window = ProcessInfo.processInfo.systemUptime
            batches = 0
            timed = 0
            gpuSeconds = 0
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - window >= 2 {
            let record: [String: Any] = [
                "window_s": now - window, "gpu_command_s": gpuSeconds,
                "batches": batches, "timed_batches": timed
            ]
            let data = try JSONSerialization.data(withJSONObject: record)
            say(String(decoding: data, as: UTF8.self))
            window = now
            batches = 0
            timed = 0
            gpuSeconds = 0
        }
    }
}
do { try run() } catch {
    FileHandle.standardError.write(Data(("Metal workload failed: \(error)\n").utf8))
    exit(1)
}
'''
CPU_WORKER = r'''
import os, sys, time
parent, limit = int(sys.argv[1]), float(sys.argv[2])
deadline = time.monotonic() + limit
value = 1
while os.getppid() == parent and time.monotonic() < deadline:
    for _ in range(10000):
        value = (value * 1664525 + 1013904223) & 0xffffffff
'''
PROBE_C = r"""
#include "SystemMonitorInternal.h"
#include <mach/mach.h>
#include <sys/sysctl.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static double stamp(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return NAN;
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}
static void num(const char *key, double v) {
    printf(",\"%s\":", key);
    if (isfinite(v)) printf("%.17g", v);
    else printf("null");
}
#define METRIC(key, ok, val) num(key, (ok) ? (double)(val) : NAN)
#define TEMP(key, t) do { \
    METRIC(key "_raw_c", (t).available, (t).rawCelsius); \
    METRIC(key "_display_c", (t).available, (t).celsius); \
    METRIC(key "_source", (t).available, (t).source); \
    METRIC(key "_valid_count", (t).available, (t).validCount); \
} while (0)

typedef struct {
    mach_port_t host;
    uint32_t ticks[CPU_STATE_MAX];
    bool previous;
    uint64_t mem_bytes;
    vm_size_t page_size;
} Ref;
static void reference(Ref *ref, double *cpu_pct, double *mem_gib, double *mem_pct) {
    *cpu_pct = *mem_gib = *mem_pct = NAN;
    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t n = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(ref->host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &n) == KERN_SUCCESS) {
        uint64_t all = 0, idle = 0;
        for (int i = 0; i < CPU_STATE_MAX; i++) {
            uint32_t curr = (uint32_t)cpu.cpu_ticks[i];
            uint32_t delta = curr - ref->ticks[i];
            if (ref->previous) {
                all += delta;
                if (i == CPU_STATE_IDLE) idle = delta;
            }
            ref->ticks[i] = curr;
        }
        if (ref->previous && all > 0) *cpu_pct = 100.0 * (double)(all - idle) / (double)all;
        ref->previous = true;
    } else ref->previous = false;
    vm_statistics64_data_t vm;
    n = HOST_VM_INFO64_COUNT;
    if (ref->mem_bytes && ref->page_size &&
        host_statistics64(ref->host, HOST_VM_INFO64, (host_info64_t)&vm, &n) == KERN_SUCCESS) {
        // Independent reading of the same Activity Monitor-style definition
        // (app + wired + compressed), not a second physical memory sensor.
        uint64_t app = vm.internal_page_count >= vm.purgeable_count ?
                       vm.internal_page_count - vm.purgeable_count : 0;
        double used = ((double)app + (double)vm.wire_count +
                       (double)vm.compressor_page_count) * (double)ref->page_size;
        if (used <= (double)ref->mem_bytes * 1.05) {
            if (used > (double)ref->mem_bytes) used = (double)ref->mem_bytes;
            *mem_gib = used / 1073741824.0;
            *mem_pct = used / (double)ref->mem_bytes * 100.0;
        }
    }
}
static double reference_gpu(void) {
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, IOServiceMatching("IOAccelerator"),
                                     &iter) != KERN_SUCCESS) return NAN;
    double gpu = NAN;
    unsigned available = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != 0) {
        CFTypeRef prop = IORegistryEntryCreateCFProperty(
            service, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        if (prop && CFGetTypeID(prop) == CFDictionaryGetTypeID()) {
            CFTypeRef value = CFDictionaryGetValue((CFDictionaryRef)prop,
                                                   CFSTR("Device Utilization %"));
            double reading = NAN;
            if (value && CFGetTypeID(value) == CFNumberGetTypeID() &&
                CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &reading) &&
                isfinite(reading) && reading >= 0 && reading <= 100) {
                gpu = reading;
                available++;
            }
        }
        if (prop) CFRelease(prop);
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);
    // Do not compare an arbitrary GPU if more than one publishes the key.
    return available == 1 ? gpu : NAN;
}
int main(void) {
    MMSystemMonitor *m = mm_monitor_create();
    if (!m) return 1;
    Ref ref = {0};
    ref.host = mach_host_self();
    size_t mem_size = sizeof(ref.mem_bytes);
    if (sysctlbyname("hw.memsize", &ref.mem_bytes, &mem_size, NULL, 0) != 0)
        ref.mem_bytes = 0;
    if (host_page_size(ref.host, &ref.page_size) != KERN_SUCCESS) ref.page_size = 0;

    char line[32];
    unsigned tick = 0;
    puts("READY"); fflush(stdout);
    while (fgets(line, sizeof(line), stdin)) {
        if (line[0] == 'Q') break;
        if (line[0] != 'S') continue;
        double temp_before = m->last_temp_uptime;
        double power_before = m->last_power_uptime;
        double disk_before = m->last_disk_uptime;
        double smart_before = m->last_smart_uptime;
        double start = stamp(), ref_cpu, ref_mem, ref_mem_pct;
        reference(&ref, &ref_cpu, &ref_mem, &ref_mem_pct);
        MMMonitorSnapshot s = {0};
        // The old API returned void, the new API returns flags. Ignore both.
        (void)mm_monitor_sample_full(m, tick == 0, true, -1, &s);
        double ref_gpu = reference_gpu();
        (void)mm_monitor_sample_disk_detail(m, &s);
        double end = stamp();
        printf("{\"start_s\":%.9f", start);
        num("end_s", end);
        num("fresh_temp", m->last_temp_uptime != temp_before);
        num("fresh_power", m->last_power_uptime != power_before);
        num("fresh_capacity", m->last_disk_uptime != disk_before);
        num("fresh_smart", m->last_smart_uptime != smart_before);
        num("ref_cpu_pct", ref_cpu);
        num("ref_gpu_pct", ref_gpu);
        num("ref_ram_gib", ref_mem);
        num("ref_ram_pct", ref_mem_pct);
        METRIC("cpu_pct", s.cpuAvailable, s.cpuUsage);
        METRIC("gpu_pct", s.gpuAvailable, s.gpuUsage);
        METRIC("ram_gib", s.memoryAvailable, s.memoryUsedGB);
        METRIC("ram_pct", s.memoryAvailable, s.memoryPercent);
        METRIC("swap_gib", s.swapAvailable, s.swapUsedGB);
        METRIC("net_rx_Bps", s.networkAvailable && s.networkRateAvailable, s.netInBps);
        METRIC("net_tx_Bps", s.networkAvailable && s.networkRateAvailable, s.netOutBps);
        METRIC("disk_read_Bps", s.diskIOAvailable && s.diskIORateAvailable, s.diskReadBps);
        METRIC("disk_write_Bps", s.diskIOAvailable && s.diskIORateAvailable, s.diskWriteBps);
        METRIC("root_used_pct", s.diskAvailable, s.diskPercent);
        METRIC("root_free_GB", s.diskAvailable, s.diskFreeGB);
        TEMP("p_hotspot", s.pCoreHotspot);
        TEMP("e_hotspot", s.eCoreHotspot);
        TEMP("gpu_hotspot", s.gpuHotspot);
        TEMP("soc_die", s.socDie);
        TEMP("ssd", s.ssdTemp);
        METRIC("fan_rpm", s.hasFan, s.fanRPM);
        METRIC("soc_W", s.hasSoCPackagePower, s.socPackagePowerW);
        METRIC("cpu_W", s.hasCPUPower, s.cpuPowerW);
        METRIC("gpu_W", s.hasGPUPower, s.gpuPowerW);
        METRIC("ane_W", s.hasANEPower, s.anePowerW);
        METRIC("dram_W", s.hasDRAMPower, s.dramPowerW);
        METRIC("system_W", s.hasSmcSystemPower, s.smcSystemPowerW);
        METRIC("adapter_W", s.hasAdapterPower, s.adapterPowerW);
        METRIC("smart_temp_c", s.hasSmart && s.smartTempAvailable, s.smartTempC);
        METRIC("smart_health_ok", s.hasSmart, s.smartStatusOK);
        METRIC("smart_wear_pct", s.hasSmart, s.smartPercentageUsed);
        puts("}"); fflush(stdout);
        tick++;
    }
    mm_monitor_destroy(m);
    if (ref.host != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), ref.host);
    return 0;
}
"""

# Metric -> freshness group, optional temperature source, comparable unit.
METRICS = {
    "cpu_pct": (None, None, "percentage points"),
    "gpu_pct": (None, None, "percentage points"),
    "ram_gib": (None, None, "GiB"),
    "ram_pct": (None, None, "percentage points"),
    "swap_gib": (None, None, "GiB"),
    "net_rx_Bps": (None, None, "B/s"),
    "net_tx_Bps": (None, None, "B/s"),
    "disk_read_Bps": (None, None, "B/s"),
    "disk_write_Bps": (None, None, "B/s"),
    "root_used_pct": ("fresh_capacity", None, "percentage points"),
    "root_free_GB": ("fresh_capacity", None, "GB"),
    "fan_rpm": ("fresh_temp", None, "RPM"),
    "smart_temp_c": ("fresh_smart", None, "°C"),
    "smart_health_ok": ("fresh_smart", None, "0/1"),
    "smart_wear_pct": ("fresh_smart", None, "percentage points"),
}
for key in ("p_hotspot", "e_hotspot", "gpu_hotspot", "soc_die", "ssd"):
    for variant in ("raw_c", "display_c"):
        METRICS[key + "_" + variant] = ("fresh_temp", key + "_source", "°C")
for key in ("soc_W", "cpu_W", "gpu_W", "ane_W", "dram_W", "system_W", "adapter_W"):
    METRICS[key] = ("fresh_power", None, "W")
REFERENCE = {"cpu_pct": "ref_cpu_pct", "gpu_pct": "ref_gpu_pct", "ram_gib": "ref_ram_gib", "ram_pct": "ref_ram_pct"}


def call(args, cwd=None, **kwargs):
    return subprocess.run([str(x) for x in args], cwd=cwd, check=True, **kwargs)


def capture(args, cwd=None):
    return call(args, cwd=cwd, stdout=subprocess.PIPE, text=True).stdout.strip()


def stop(proc):
    """Only stop a process started by this script."""
    if proc is None or proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)


def iso_now():
    return datetime.now(timezone.utc).isoformat()


def csv_file(path, rows):
    with path.open("w", newline="", encoding="utf-8") as out:
        if not rows:
            return
        fields = list(dict.fromkeys(k for row in rows for k in row))
        writer = csv.DictWriter(out, fieldnames=fields, extrasaction="raise")
        writer.writeheader()
        writer.writerows(rows)


def percentile(values, p):
    if not values:
        return None
    xs = sorted(values)
    i = (len(xs) - 1) * p
    lo = int(i)
    hi = min(lo + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (i - lo)


def median(values):
    return statistics.median(values) if values else None


def errors(values):
    if not values:
        return {"n": 0, "bias": None, "mae": None, "p95_abs": None,
                "max_abs": None, "rmse": None}
    absolute = [abs(v) for v in values]
    return {"n": len(values), "bias": statistics.mean(values),
            "mae": statistics.mean(absolute), "p95_abs": percentile(absolute, .95),
            "max_abs": max(absolute), "rmse": math.sqrt(statistics.mean(v*v for v in values))}


def ensure_quit():
    running = subprocess.run(["pgrep", "-x", "MiniMonitor"], capture_output=True, text=True)
    if running.returncode == 0:
        raise RuntimeError("MiniMonitor masih berjalan (PID " + running.stdout.strip().replace("\n", ", ")
                           + "). Quit dari menu bar dahulu; script tidak akan mematikannya.")
    if running.returncode != 1:
        raise RuntimeError("pgrep gagal: " + running.stderr.strip())


def compile_helpers(work, trees, out, include_sensors, include_gpu=False):
    resource = work / "process_usage.c"
    resource.write_text(RESOURCE_C)
    cmd = ["xcrun", "clang", "-O2", "-arch", "arm64", "-mcpu=apple-m4",
           "-Wall", "-Wextra", "-mmacosx-version-min=27.0"]
    with (out / "helper-build.log").open("w") as log:
        call(cmd + [resource, "-o", work / "process_usage"], stdout=log, stderr=subprocess.STDOUT)
        call([work / "process_usage", "--self-test"], stdout=log, stderr=subprocess.STDOUT)
        if include_gpu:
            gpu_source = work / "gpu_load.swift"
            gpu_source.write_text(GPU_SWIFT)
            call(["xcrun", "swiftc", "-O", "-target", "arm64-apple-macos27.0",
                  gpu_source, "-framework", "Metal", "-o", work / "gpu_load"],
                 stdout=log, stderr=subprocess.STDOUT)
        if not include_sensors:
            return
        source = work / "sensor_probe.c"
        source.write_text(PROBE_C)
        for version, tree in trees.items():
            call(cmd + ["-I", tree, source] + [tree / s for s in SOURCES] +
                 ["-framework", "CoreFoundation", "-framework", "IOKit",
                  "-framework", "SystemConfiguration", "-lm",
                  "-o", work / ("probe_" + version)], stdout=log, stderr=subprocess.STDOUT)


def get_usage(helper, pid):
    t0 = time.monotonic()
    raw = capture([helper, str(pid)]).split(",")
    if len(raw) != 7:
        raise RuntimeError("Unexpected process usage response: " + repr(raw))
    cpu_ns, rss, footprint = map(int, raw[:3])
    ticks = tuple(map(int, raw[3:])) if all(x != "NA" for x in raw[3:]) else None
    return ((t0 + time.monotonic()) / 2, cpu_ns, rss / MIB, footprint / MIB, ticks)


def host_cpu_pct(previous, current):
    if previous is None or current is None:
        return None
    deltas = [(b-a) & 0xffffffff for a, b in zip(previous, current)]
    total = sum(deltas)
    return 100.0 * (total - deltas[2]) / total if total else None


class Workload:
    """Only child processes owned by this run; GPU starts before CPU workers.
    The manual UI prompts take place outside high-load windows."""
    def __init__(self, profile, work, out, tag, args):
        self.profile, self.work, self.out, self.tag, self.args = profile, work, out, tag, args
        self.children = []
        self.log = None
        self.gpu = None
        self.limit = args.warmup + max(args.seconds, args.alerts_seconds or 0, args.sensor_seconds) + 360

    def start(self):
        try:
            if self.profile in ("gpu-load", "mixed"):
                path = self.out / ("gpu-workload-" + self.tag + ".log")
                self.log = path.open("w")
                self.gpu = subprocess.Popen([str(self.work / "gpu_load"), str(os.getpid()), str(self.limit)],
                                            stdout=self.log, stderr=subprocess.STDOUT)
                self.children.append(self.gpu)
                deadline = time.monotonic() + 90
                while True:
                    self.check()
                    if "READY" in path.read_text(errors="replace").splitlines():
                        break
                    if time.monotonic() >= deadline:
                        raise RuntimeError("Metal workload didn't complete initial dispatch; see GPU log.")
                    time.sleep(.2)
            if self.profile in ("cpu-load", "mixed"):
                for _ in range(self.args.load_workers):
                    self.children.append(subprocess.Popen([sys.executable, "-c", CPU_WORKER,
                                                           str(os.getpid()), str(self.limit)],
                                                           stdout=subprocess.DEVNULL,
                                                           stderr=subprocess.DEVNULL))
            self.check()
        except BaseException:
            self.close()
            raise

    def check(self):
        for child in self.children:
            if child.poll() is not None:
                raise RuntimeError(f"Workload {self.tag} exited ({child.returncode}); see logs.")

    def close(self):
        try:
            for child in reversed(self.children):
                stop(child)
        finally:
            self.children.clear()
            if self.log:
                self.log.close()
                self.log = None

    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *_):
        self.close()


def app_run(version, mode, round_no, tree, helper, out, args, profile="idle"):
    ensure_quit()
    app = tree / "MiniMonitor.app/Contents/MacOS/MiniMonitor"
    tag = f"{profile}-{mode}-r{round_no}-{version}"
    seconds = args.alerts_seconds if mode == "alerts" and args.alerts_seconds else args.seconds
    print(f"\n[RESOURCE] {tag} | warm-up {args.warmup}s + measure {seconds}s", flush=True)
    workload = Workload(profile, helper.parent, out, tag, args)
    rows = []
    proc = None
    with (out / (tag + ".log")).open("w") as log:
        try:
            # Argument-domain overrides for this process; do not use defaults write.
            proc = subprocess.Popen([str(app), "-detailedMenuBar",
                                     "YES" if mode == "detailed" else "NO",
                                     "-alertsEnabled", "YES" if mode == "alerts" else "NO"],
                                    stdout=log, stderr=subprocess.STDOUT)
            if mode == "open":
                if not sys.stdin.isatty():
                    raise RuntimeError("Mode open membutuhkan Terminal interaktif.")
                time.sleep(3)
                input("Tekan Enter saat siap. Anda punya 10 detik untuk membuka Overview: ")
                print("Buka popover sekarang; jangan klik Terminal atau tempat lain sampai pengukuran selesai.",
                      flush=True)
                time.sleep(10)
            elif mode == "alerts":
                if not sys.stdin.isatty():
                    raise RuntimeError("Mode alerts membutuhkan Terminal interaktif.")
                time.sleep(3)
                answer = input(
                    "Pastikan notifikasi MiniMonitor sudah diizinkan, klik kanan ikon, "
                    "periksa Alerts dicentang, tutup menu, ketik yes jika benar: ").strip().lower()
                if answer != "yes":
                    raise RuntimeError("Alerts belum terverifikasi; run dibatalkan.")
            workload.start()
            time.sleep(args.warmup)
            workload.check()
            if proc.poll() is not None:
                raise RuntimeError(f"App {tag} exited {proc.returncode}; see its log.")
            base = get_usage(helper, proc.pid)
            prev = base
            deadline = base[0] + seconds
            index = 0
            def append_sample(cur):
                nonlocal prev, index
                elapsed = cur[0] - prev[0]
                cpu = None if elapsed <= 0 or cur[1] < prev[1] else (
                    100.0 * (cur[1] - prev[1]) / 1e9 / elapsed)
                if index and elapsed > max(5.0, args.interval * 2.5):
                    raise RuntimeError("Jeda sampling terlalu panjang (sleep/stall); ulangi benchmark.")
                rows.append({"profile": profile, "mode": mode, "round": round_no, "version": version,
                             "index": index, "utc": iso_now(), "elapsed_s": cur[0]-base[0],
                             "cpu_total_ns": cur[1], "cpu_interval_pct_one_core": cpu if index else None,
                             "rss_mib": cur[2], "footprint_mib": cur[3],
                             "host_cpu_pct": host_cpu_pct(prev[4], cur[4]) if index else None})
                prev = cur
                index += 1
            append_sample(base)
            while prev[0] < deadline:
                next_at = min(base[0] + index * args.interval, deadline)
                time.sleep(max(0, next_at - time.monotonic()))
                if proc.poll() is not None:
                    raise RuntimeError(f"App {tag} exited during benchmark ({proc.returncode}).")
                workload.check()
                append_sample(get_usage(helper, proc.pid))
            last = prev
            elapsed = last[0] - base[0]
            cpu_seconds = (last[1] - base[1]) / 1e9
            if elapsed <= 0 or cpu_seconds < 0:
                raise RuntimeError("Invalid CPU time delta")
            # End the load before asking for any manual observations.
            workload.check()
            workload.close()
            ui_verified = "not-checked"
            notifications = ""
            observation = ""
            if mode == "open":
                print("Pengukuran selesai. Lihat popover sebelum kembali ke Terminal.", flush=True)
                ui_verified = input("Overview tetap terbuka sepanjang run? (yes/no/unknown): ").strip().lower()
                if ui_verified not in ("yes", "no"):
                    ui_verified = "unknown"
                observation = input("Catatan tampilan/sensor (opsional, Enter untuk lewati): ").strip()
            elif mode == "alerts":
                ui_verified = input("Alerts tetap aktif sepanjang run? (yes/no/unknown): ").strip().lower()
                if ui_verified not in ("yes", "no"):
                    ui_verified = "unknown"
                notifications = input("Jumlah notifikasi MiniMonitor yang terlihat (0/angka/unknown): ").strip()
                if not notifications.isdecimal():
                    notifications = "unknown"
                observation = input("Jenis notifikasi/catatan (opsional, Enter untuk lewati): ").strip()
            summary = {"profile": profile, "mode": mode, "round": round_no, "version": version,
                       "ui_verified": ui_verified, "observed_notifications": notifications,
                       "ui_observation": observation,
                       "duration_s": elapsed, "cpu_seconds": cpu_seconds,
                       "host_cpu_median_pct": median([r["host_cpu_pct"] for r in rows if r["host_cpu_pct"] is not None]),
                       "host_cpu_p95_pct": percentile([r["host_cpu_pct"] for r in rows if r["host_cpu_pct"] is not None], .95),
                       "avg_cpu_pct_one_core": 100 * cpu_seconds / elapsed,
                       "rss_median_mib": median([r["rss_mib"] for r in rows]),
                       "rss_peak_mib": max(r["rss_mib"] for r in rows),
                       "footprint_median_mib": median([r["footprint_mib"] for r in rows]),
                       "footprint_peak_mib": max(r["footprint_mib"] for r in rows)}
            print(f"  CPU {summary['avg_cpu_pct_one_core']:.3f}% of one core; "
                  f"footprint median {summary['footprint_median_mib']:.2f} MiB", flush=True)
            return rows, summary
        finally:
            try:
                workload.close()
            finally:
                try:
                    if rows:
                        csv_file(out / (tag + ".csv"), rows)
                finally:
                    stop(proc)


class Probe:
    def __init__(self, executable, log):
        self.log = log.open("w")
        try:
            self.proc = subprocess.Popen([str(executable)], stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE, stderr=self.log, text=True, bufsize=1)
        except BaseException:
            self.log.close()
            raise
        self.inbox = queue.Queue()
        def read():
            try:
                for line in self.proc.stdout:
                    self.inbox.put(line.strip())
            finally:
                self.inbox.put(None)
        threading.Thread(target=read, daemon=True).start()

    def receive(self, timeout=60):
        try:
            line = self.inbox.get(timeout=timeout)
        except queue.Empty:
            raise RuntimeError("Sensor probe timeout; see its log.") from None
        if line is None:
            raise RuntimeError(f"Sensor probe exited ({self.proc.poll()}); see its log.")
        return line

    def send(self, command):
        self.proc.stdin.write(command + "\n")
        self.proc.stdin.flush()

    def close(self):
        try:
            if self.proc.poll() is None:
                self.send("Q")
                try:
                    self.proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    pass
        except (OSError, BrokenPipeError):
            pass
        finally:
            stop(self.proc)
            self.log.close()


def sensor_phase(phase, work, out, args):
    print(f"\n[SENSOR] {phase}: paired probes, not measuring app CPU/RAM here", flush=True)
    ensure_quit()
    workload = Workload(phase, work, out, "sensor-" + phase, args)
    probes = {}
    rows = []
    try:
        workload.start()
        # Start both concurrently so setup/first baselines are comparable.
        for version in ("before", "after"):
            probes[version] = Probe(work / ("probe_" + version),
                                    out / (f"sensor-{phase}-{version}.log"))
        for p in probes.values():
            if p.receive(timeout=120) != "READY":
                raise RuntimeError("Unexpected probe setup output")
        start = time.monotonic()
        end = start + args.warmup + args.sensor_seconds
        index = 0
        while True:
            scheduled = start + index * args.sensor_interval
            if scheduled >= end:
                break
            time.sleep(max(0, scheduled - time.monotonic()))
            workload.check()
            app_delay = time.monotonic() - start
            # Alternate dispatch order, mitigating tiny systematic start skew.
            order = ("before", "after") if index % 2 == 0 else ("after", "before")
            for v in order:
                probes[v].send("S")
            samples = {v: json.loads(probes[v].receive()) for v in order}
            a, b = samples["before"], samples["after"]
            skew = abs(a["start_s"] - b["start_s"])
            midpoint_skew = abs((a["start_s"] + a["end_s"] -
                                 b["start_s"] - b["end_s"]) / 2)
            durations = [x["end_s"] - x["start_s"] for x in (a, b)]
            pair_ok = (max(skew, midpoint_skew) <= args.max_skew and
                       max(durations) <= args.sensor_interval and min(durations) >= 0)
            for v, sample in samples.items():
                rows.append({"phase": phase, "pair": index, "version": v,
                             "utc": iso_now(), "warmup": int(app_delay < args.warmup),
                             "pair_skew_s": skew, "pair_midpoint_skew_s": midpoint_skew,
                             "pair_timing_ok": int(pair_ok),
                             "duration_s": sample["end_s"]-sample["start_s"], **sample})
            index += 1
        return rows
    finally:
        if rows:
            csv_file(out / (f"sensors-{phase}.csv"), rows)
        try:
            for p in probes.values():
                p.close()
        finally:
            workload.close()


def summarize_resources(runs):
    rows = []
    fields = ("avg_cpu_pct_one_core", "rss_median_mib", "rss_peak_mib",
              "footprint_median_mib", "footprint_peak_mib")
    for profile, mode in dict.fromkeys((r.get("profile", "idle"), r["mode"]) for r in runs):
        all_runs = [r for r in runs if r["mode"] == mode and r.get("profile", "idle") == profile]
        # Interactive results are only comparable when the intended UI mode was confirmed.
        if mode in ("open", "alerts"):
            rounds = {}
            for run in all_runs:
                if run.get("ui_verified") == "yes":
                    rounds.setdefault(run.get("round", 0), set()).add(run["version"])
            comparable = {n for n, versions in rounds.items() if versions == {"before", "after"}}
            subset = [run for run in all_runs if run.get("round", 0) in comparable
                      and run.get("ui_verified") == "yes"]
        else:
            subset = all_runs
        for metric in fields:
            before = [r[metric] for r in subset if r["version"] == "before"]
            after = [r[metric] for r in subset if r["version"] == "after"]
            a, b = median(before), median(after)
            rows.append({"profile": profile, "mode": mode, "metric": metric,
                         "excluded_unverified": len(all_runs)-len(subset), "before_runs": len(before),
                         "after_runs": len(after), "before_median": a,
                         "after_median": b, "after_minus_before": b-a if a is not None and b is not None else None,
                         "reduction_pct": (100*(a-b)/a) if a is not None and b is not None and a>0 else None})
    return rows


def summarize_sensors(rows):
    phases = dict.fromkeys(r["phase"] for r in rows)
    results, refs, diagnostics = [], [], []
    for phase in phases:
        pairs = {}
        for r in rows:
            if r["phase"] == phase and not r["warmup"]:
                pairs.setdefault(r["pair"], {})[r["version"]] = r
        pairs = [v for v in pairs.values() if "before" in v and "after" in v]
        qualified = [v for v in pairs if v["before"]["pair_timing_ok"] and v["after"]["pair_timing_ok"]]
        diagnostics.append({"phase": phase, "pairs_total": len(pairs), "pairs_timing_ok": len(qualified),
                            "pairs_timing_rejected": len(pairs)-len(qualified),
                            "max_skew_s": max([p["before"]["pair_skew_s"] for p in pairs], default=None)})
        for metric, (fresh, source, unit) in METRICS.items():
            diffs = []
            stats = dict(before_attempts=0, after_attempts=0, before_available=0, after_available=0,
                         both_fresh=0, freshness_mismatch=0, availability_mismatch=0, source_mismatch=0)
            for p in qualified:
                a, b = p["before"], p["after"]
                fa, fb = (bool(a.get(fresh)), bool(b.get(fresh))) if fresh else (True, True)
                va, vb = a.get(metric), b.get(metric)
                stats["before_attempts"] += int(fa)
                stats["after_attempts"] += int(fb)
                stats["before_available"] += int(fa and va is not None)
                stats["after_available"] += int(fb and vb is not None)
                if fa != fb:
                    stats["freshness_mismatch"] += 1
                if not (fa and fb):
                    continue  # never compare cached values as fresh
                stats["both_fresh"] += 1
                if (va is None) != (vb is None):
                    stats["availability_mismatch"] += 1
                if va is None or vb is None:
                    continue
                if source and a.get(source) != b.get(source):
                    stats["source_mismatch"] += 1
                    continue  # do not mix sensor tiers
                diffs.append(vb-va)
            results.append({"phase": phase, "metric": metric, "unit": unit, **stats, **errors(diffs)})
        for metric, ref in REFERENCE.items():
            for version in ("before", "after"):
                diffs = []
                for pair in qualified:
                    r = pair[version]
                    if r.get(metric) is not None and r.get(ref) is not None:
                        diffs.append(r[metric]-r[ref])
                refs.append({"phase": phase, "version": version, "metric": metric,
                             "reference": ref, **errors(diffs)})
    return results, refs, diagnostics


def fmt(value, digits=3):
    return "N/A" if value is None else f"{value:.{digits}f}"


def report(out, meta, runs, rows):
    resource = summarize_resources(runs)
    sensor, ref, diag = summarize_sensors(rows)
    csv_file(out / "resource_runs.csv", runs)
    csv_file(out / "resource_comparison.csv", resource)
    csv_file(out / "sensor_raw.csv", rows)
    csv_file(out / "sensor_comparison.csv", sensor)
    csv_file(out / "os_reference_errors.csv", ref)
    csv_file(out / "sensor_diagnostics.csv", diag)
    load_rows = []
    for phase in dict.fromkeys(r["phase"] for r in rows):
        for version in ("before", "after"):
            for key in ("ref_cpu_pct", "ref_gpu_pct", "cpu_pct", "gpu_pct"):
                values = [r[key] for r in rows if r["phase"] == phase and r["version"] == version
                          and not r["warmup"] and r["pair_timing_ok"] and r.get(key) is not None]
                load_rows.append({"phase": phase, "version": version, "metric": key,
                                  "n": len(values), "median_pct": median(values),
                                  "p95_pct": percentile(values, .95)})
    if load_rows:
        csv_file(out / "load_summary.csv", load_rows)
    # Read completed Metal timing windows; missing timestamps are never treated as zero.
    gpu_windows = []
    for path in sorted(out.glob("gpu-workload-*.log")):
        for line in path.read_text(errors="replace").splitlines():
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(row, dict) or "window_s" not in row:
                continue
            valid = (row["window_s"] > 0 and row["batches"] > 0 and
                     row["timed_batches"] == row["batches"])
            gpu_windows.append({"workload": path.stem, **row,
                                "gpu_command_duty_pct": 100 * row["gpu_command_s"] / row["window_s"]
                                if valid else None})
    if gpu_windows:
        csv_file(out / "gpu_workload_windows.csv", gpu_windows)
    lines = ["# MiniMonitor M4 A/B benchmark", "",
             f"- Before: `{meta['before']}`", f"- After: `{meta['after']}`",
             f"- Hardware: {meta['chip']} | {meta['macos']}",
             f"- Resource: {meta['options']['seconds']}s / run, {meta['options']['rounds']} rounds per mode.",
             "- Popover closed and Alerts disabled for compact/detailed. Open/Alerts mode is user-confirmed, not automatically verified; unconfirmed runs are excluded from summaries but retained in raw CSV.",
             "- CPU/GPU load profiles are separated. resource_runs.csv records host CPU median/P95 during app runs. Metal command-buffer timing is workload duty cycle, not the GPU device-utilization percentage.",
             "- CPU % uses cumulative process CPU time converted from Mach ticks to nanoseconds: 100% = one logical core. Positive reduction is improvement.",
             "- RAM is process RSS and physical footprint in MiB. Footprint is generally more informative on macOS.",
             "", "## Process resource comparison (median of runs)", "",
             "| Profile | Mode | Metric | Before | After | Reduction % | Unverified runs excluded |",
             "|---|---|---|---:|---:|---:|---:|"]
    for r in resource:
        lines.append(f"| {r['profile']} | {r['mode']} | {r['metric']} | {fmt(r['before_median'])} | "
                     f"{fmt(r['after_median'])} | {fmt(r['reduction_pct'],2)} | {r['excluded_unverified']} |")
    lines += ["", "## Sensor comparison (after − before)", "",
              "Paired full + disk-detail C probes. Warm-up and pairs with start/midpoint timing skew beyond the configured limit are excluded. "
              "Only simultaneous fresh attempts and same temperature source are compared; unavailable values are omitted, not treated as zero. "
              "Two concurrent samplers add overhead, so these data are not used to measure process resource usage.",
              "", "| Phase | Metric | Unit | Comparable n | Before available/attempts | After available/attempts | MAE | P95 abs | Source mismatches |",
              "|---|---|---|---:|---:|---:|---:|---:|---:|"]
    for r in sensor:
        lines.append(f"| {r['phase']} | {r['metric']} | {r['unit']} | {r['n']} | "
                     f"{r['before_available']}/{r['before_attempts']} | {r['after_available']}/{r['after_attempts']} | "
                     f"{fmt(r['mae'])} | {fmt(r['p95_abs'])} | {r['source_mismatch']} |")
    lines += ["", "## Independent OS read checks (sampler − OS reference)", "",
              "CPU uses HOST_CPU_LOAD_INFO, memory uses an independent HOST_VM_INFO64 read of the same definition, "
              "GPU uses a separate IORegistry read of the same driver counter (not a physical reference); "
              "differences can include timing and counter granularity. This is an OS-level cross-check, not physical calibration.",
              "", "| Phase | Version | Metric | n | Bias | MAE | P95 abs |", "|---|---|---|---:|---:|---:|---:|"]
    for r in ref:
        lines.append(f"| {r['phase']} | {r['version']} | {r['metric']} | {r['n']} | "
                     f"{fmt(r['bias'])} | {fmt(r['mae'])} | {fmt(r['p95_abs'])} |")
    lines += ["", "## Pairing quality"]
    for d in diag:
        lines.append(f"- {d['phase']}: {d['pairs_timing_ok']}/{d['pairs_total']} timing-qualified pairs. "
                     f"Max start skew {fmt(d['max_skew_s'])} s.")
    if load_rows:
        lines += ["", "## Load actually observed (not assumed from worker count)",
                  "| Phase | Version | Metric | Valid n | Median % | P95 % |",
                  "|---|---|---|---:|---:|---:|"]
        for r in load_rows:
            lines.append(f"| {r['phase']} | {r['version']} | {r['metric']} | {r['n']} | "
                         f"{fmt(r['median_pct'],2)} | {fmt(r['p95_pct'],2)} |")
    if gpu_windows:
        lines += ["", "## Metal workload verification",
                  "Per-window GPU command-buffer execution time as a share of measured wall time. "
                  "Not equivalent to device utilization or a calibration reference; initial/partial windows may differ.",
                  "", "| Workload | Valid windows | Median command duty % |", "|---|---:|---:|"]
        for workload in dict.fromkeys(r["workload"] for r in gpu_windows):
            values = [r["gpu_command_duty_pct"] for r in gpu_windows
                      if r["workload"] == workload and r["gpu_command_duty_pct"] is not None]
            lines.append(f"| {workload} | {len(values)} | {fmt(median(values),2)} |")
    lines += ["", "## Interpretation and limitations",
              "- Check comparable sample counts and availability before comparing MAE. N/A or a low n is inconclusive.",
              "- Temperature, fan, GPU, power, disk and network values are **agreement/regression checks**, not proof of absolute accuracy.",
              "- For absolute hardware accuracy use a calibrated independent reference (e.g. external wall power meter for matched whole-system W). "
              "Do not compare whole-system wall power to SoC package W.",
              "- Rates and temperatures can legitimately vary with load; timing-qualified pairs reduce, but do not eliminate, that effect.",
              "- The C probe does not call CoreWLAN (Wi-Fi signal and connection UI are not validated), does not exercise AppKit layout, "
              "and does not test the opt-in alert state machine; those require app-level tests.",
              "- Resource results include the app process only, not WindowServer or system-wide power; do not claim energy savings from this test alone. Alerts mode tests resource cost and records user-observed notifications, not notification correctness. No notification during normal load is not a failure; no dangerous thermal, memory, or disk conditions are induced.",
              "- No fixed pass/fail tolerance is asserted: compare results under repeatable idle and workload phases. "
              "A single run, small device fluctuations or different background jobs can distort A/B results.",
              "- Raw per-run CSVs, logs and metadata.json are saved alongside this report.", ""]
    (out / "report.md").write_text("\n".join(lines), encoding="utf-8")
    print("\n=== RESOURCE SUMMARY ===")
    for r in resource:
        if r["metric"] in ("avg_cpu_pct_one_core", "footprint_median_mib", "rss_median_mib"):
            print(f"{r['profile']:9} {r['mode']:9} {r['metric']:26} {fmt(r['before_median'])} → {fmt(r['after_median'])} "
                  f"(reduction {fmt(r['reduction_pct'],2)}%)")
    print(f"\nReport: {out / 'report.md'}", flush=True)


def self_test():
    assert percentile([1, 3], .95) == 2.9
    assert errors([-2, 2])["mae"] == 2 and errors([-2, 2])["bias"] == 0
    assert errors([])["n"] == 0 and errors([])["mae"] is None
    assert host_cpu_pct((0,0,0,0),(75,5,20,0)) == 80
    assert host_cpu_pct((0xffffffff,0,0,0),(3,0,4,0)) == 50
    assert host_cpu_pct(None,(0,0,0,0)) is None
    def row(pair, version, value, fresh=1, source=1, ok=1, warmup=0):
        return {"phase": "idle", "pair": pair, "version": version,
                "warmup": warmup, "pair_timing_ok": ok, "pair_skew_s": .01,
                "fresh_temp": fresh, "p_hotspot_raw_c": value, "p_hotspot_source": source,
                "cpu_pct": 20, "ref_cpu_pct": 19}
    pairs = []
    for i, (a,b) in enumerate([(40, 41), (40, None), (40, 50), (40, 50), (40,50), (40,50)]):
        pairs.extend([row(i,"before",a,ok=int(i!=4),warmup=int(i==5)),
                      row(i,"after",b,fresh=int(i!=2),source=(2 if i==3 else 1),
                          ok=int(i!=4),warmup=int(i==5))])
    result, ref, diag = summarize_sensors(pairs)
    m = next(x for x in result if x["metric"] == "p_hotspot_raw_c")
    assert m["n"] == 1 and m["mae"] == 1
    assert m["freshness_mismatch"] == 1 and m["source_mismatch"] == 1
    assert m["availability_mismatch"] == 1
    assert diag[0]["pairs_timing_rejected"] == 1 and diag[0]["pairs_total"] == 5
    assert next(x for x in ref if x["metric"] == "cpu_pct")["mae"] == 1
    test_runs = [dict(mode="compact",version=v,avg_cpu_pct_one_core=c,
                 rss_median_mib=20,rss_peak_mib=30,footprint_median_mib=10,footprint_peak_mib=15)
                 for v,c in (("before",2),("after",1))]
    assert summarize_resources(test_runs)[0]["reduction_pct"] == 50
    checked = [dict(x, mode="open", profile="mixed", round=1, ui_verified="yes") for x in test_runs]
    unverified = [dict(x, mode="open", profile="mixed", round=2,
                       ui_verified="no" if x["version"] == "after" else "yes") for x in test_runs]
    result = summarize_resources(checked + unverified)[0]
    assert result["before_runs"] == result["after_runs"] == 1
    assert result["excluded_unverified"] == 2 and result["reduction_pct"] == 50
    with tempfile.TemporaryDirectory() as d:
        # Verify the persistent child cleanup, without exercising Metal or hardware.
        from types import SimpleNamespace
        args = SimpleNamespace(warmup=4, seconds=10, alerts_seconds=None, sensor_seconds=0, load_workers=1)
        work = Workload("cpu-load", pathlib.Path(d), pathlib.Path(d), "test", args)
        with work:
            child = work.children[0]
            assert child.poll() is None
        assert child.poll() is not None
        # GPU log parser keeps missing timers distinct from zero.
        pathlib.Path(d, "gpu-workload-test.log").write_text(
            'READY\n{"window_s": 2, "gpu_command_s": 1.8, "batches": 10, "timed_batches": 10}\n'
            '{"window_s": 2, "gpu_command_s": 0, "batches": 10, "timed_batches": 0}\n')
        report(pathlib.Path(d), {"before":"A","after":"B","chip":"test","macos":"test",
                                "options":{"seconds":30,"rounds":1}}, checked, pairs)
        with pathlib.Path(d, "gpu_workload_windows.csv").open() as f:
            windows = list(csv.DictReader(f))
        assert float(windows[0]["gpu_command_duty_pct"]) == 90
        assert windows[1]["gpu_command_duty_pct"] == ""
    with tempfile.TemporaryDirectory() as d:
        report(pathlib.Path(d), {"before":"A","after":"B","chip":"test","macos":"test",
                                "options":{"seconds":30,"rounds":1}},
               test_runs, pairs)
        assert (pathlib.Path(d)/"report.md").exists()
    print("PASS: synthetic report, pairing, freshness, source, UI verification, load logging and cleanup (not hardware).")


def parse_args():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", type=pathlib.Path, default=pathlib.Path.cwd(),
                   help="MiniMonitor git repository (default current directory)")
    p.add_argument("--before", default=BEFORE, help="baseline commit/ref")
    p.add_argument("--after", default=AFTER, help="optimized commit/ref")
    p.add_argument("--out", type=pathlib.Path, default=None, help="new results directory (must not exist)")
    p.add_argument("--seconds", type=float, default=60, help="process measurement seconds per run (default 60)")
    p.add_argument("--warmup", type=float, default=15, help="warm-up seconds before measurement (default 15)")
    p.add_argument("--cooldown", type=float, default=3, help="idle seconds between runs/phases (default 3)")
    p.add_argument("--rounds", type=int, default=2, help="number of paired runs per mode; order AB, BA ...")
    p.add_argument("--interval", type=float, default=2, help="process resource polling interval (seconds)")
    p.add_argument("--modes", default="compact,detailed", help="comma-separated compact,detailed,open,alerts (last two interactive)")
    p.add_argument("--sensor-seconds", type=float, default=120, help="sensor measurement per phase; 0 skips sensors")
    p.add_argument("--sensor-interval", type=float, default=2.1, help="sensor probe cadence, seconds")
    p.add_argument("--max-skew", type=float, default=.75, help="maximum allowed paired-probe start skew, seconds")
    p.add_argument("--load-workers", type=int, default=0, help="CPU workers (0-10, 8 recommended for Mac mini M4)")
    p.add_argument("--gpu-load", action="store_true", help="native Metal GPU-load sensor phase; mixed when CPU workers enabled")
    p.add_argument("--resource-loads", default="idle",
                   help="comma-separated idle,cpu-load,gpu-load,mixed profiles for app runs")
    p.add_argument("--alerts-seconds", type=float, default=None, help="override resource seconds for alerts mode (360 recommended)")
    p.add_argument("--sensor-only", action="store_true", help="skip app resource runs; run only sensor phases")
    checks = p.add_mutually_exclusive_group()
    checks.add_argument("--self-test", action="store_true",
                        help="run portable synthetic reporting tests; no actual measurement")
    checks.add_argument("--check-native", action="store_true",
                        help="compile/link embedded macOS helpers against the current checkout; do not start them")
    args = p.parse_args()
    if args.self_test or args.check_native:
        return args
    numeric = [args.seconds,args.warmup,args.cooldown,args.interval,args.sensor_seconds,args.sensor_interval,args.max_skew]
    if (not all(math.isfinite(x) for x in numeric) or args.seconds < 10 or args.warmup < 4
        or args.cooldown < 0 or args.interval < .5 or args.interval > args.seconds or args.rounds < 1
        or args.sensor_seconds < 0 or args.sensor_interval < 1.5 or args.max_skew <= 0
        or args.load_workers not in range(11)
        or (args.alerts_seconds is not None and
            (not math.isfinite(args.alerts_seconds) or args.alerts_seconds < args.interval or args.alerts_seconds < 10))):
        p.error("invalid duration, interval, rounds or load workers")
    args.modes = [x.strip() for x in args.modes.split(",") if x.strip()]
    if (not args.modes or len(set(args.modes)) != len(args.modes)
        or any(x not in ("compact","detailed","open","alerts") for x in args.modes)):
        p.error("--modes expects unique compact,detailed,open,alerts values")
    args.resource_loads = [x.strip() for x in args.resource_loads.split(",") if x.strip()]
    if (not args.resource_loads or len(set(args.resource_loads)) != len(args.resource_loads)
            or any(x not in ("idle", "cpu-load", "gpu-load", "mixed") for x in args.resource_loads)):
        p.error("--resource-loads expects unique idle,cpu-load,gpu-load,mixed profiles")
    if any(x in ("cpu-load", "mixed") for x in args.resource_loads) and not args.load_workers:
        p.error("CPU resource load requires --load-workers")
    if any(x in ("gpu-load", "mixed") for x in args.resource_loads) and not args.gpu_load:
        p.error("GPU resource load requires --gpu-load")
    if args.sensor_only and not args.sensor_seconds:
        p.error("--sensor-only requires --sensor-seconds > 0")
    if not args.sensor_only and any(x in ("open", "alerts") for x in args.modes) and not sys.stdin.isatty():
        p.error("open/alerts modes require interactive Terminal")
    if args.sensor_seconds and args.sensor_seconds < args.sensor_interval * 3:
        p.error("sensor phase is too short for at least three samples")
    return args


def check_native(repo_path):
    """CI-safe: check SDK declarations and links without accessing any sensors."""
    if platform.system() != "Darwin":
        raise RuntimeError("--check-native requires the macOS SDK.")
    repo = pathlib.Path(capture(["git", "-C", repo_path.expanduser(),
                                 "rev-parse", "--show-toplevel"]))
    with tempfile.TemporaryDirectory(prefix="minimonitor-native-check-") as d:
        work = pathlib.Path(d)
        try:
            compile_helpers(work, {"current": repo}, work, True, True)
        except subprocess.CalledProcessError:
            log = work / "helper-build.log"
            if log.exists():
                print(log.read_text(), file=sys.stderr)
            raise
    print("PASS: native helpers including Metal workload compiled and linked; CPU time conversion tested (no sensor/GPU sampling).")


def main():
    args = parse_args()
    if args.self_test:
        self_test()
        return
    if args.check_native:
        check_native(args.repo)
        return
    # SIGTERM also runs the same cleanup path as Ctrl-C.
    def interrupted(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("Run natively on Apple Silicon macOS, not Linux or Rosetta.")
    if os.geteuid() == 0:
        raise RuntimeError("Run as normal GUI user, not root/sudo.")
    macos = capture(["sw_vers", "-productVersion"])
    if int(macos.split(".")[0]) < 27:
        raise RuntimeError("These revisions require macOS 27 or later.")
    ensure_quit()
    chip = capture(["sysctl", "-n", "machdep.cpu.brand_string"])
    if "M4" not in chip:
        raise RuntimeError(f"Target is M4, detected {chip!r}. Do not mix hardware in the comparison.")
    logical_cpus = int(capture(["sysctl", "-n", "hw.logicalcpu"]))
    if args.load_workers > logical_cpus:
        raise RuntimeError("CPU worker count exceeds logical CPU count.")
    repo = pathlib.Path(capture(["git","-C",args.repo.expanduser(),"rev-parse","--show-toplevel"]))
    shas = {}
    for version, ref in (("before",args.before),("after",args.after)):
        try:
            shas[version] = capture(["git","-C",repo,"rev-parse","--verify","--end-of-options",ref+"^{commit}"])
        except subprocess.CalledProcessError:
            raise RuntimeError(f"Commit {ref} not available. Run git fetch origin main first (unshallow if needed).")
    if shas["before"] == shas["after"]:
        raise RuntimeError("Before and after resolve to the same commit.")
    out = (args.out or pathlib.Path.cwd() / ("mm-benchmark-" + datetime.now().strftime("%Y%m%d-%H%M%S"))).expanduser().resolve()
    out.mkdir(parents=True, exist_ok=False)
    meta = {"utc_start":iso_now(),"before":shas["before"],"after":shas["after"],
            "chip":chip,"macos":macos,"model":capture(["sysctl","-n","hw.model"]),
            "physical_memory_bytes":capture(["sysctl","-n","hw.memsize"]),
            "logical_cpu_count":capture(["sysctl","-n","hw.logicalcpu"]),
            "clang":capture(["xcrun","clang","--version"]),
            "swift":capture(["xcrun","swiftc","--version"]),
            "options":{k:str(v) if isinstance(v,pathlib.Path) else v for k,v in vars(args).items()}}
    (out/"metadata.json").write_text(json.dumps(meta,indent=2)+"\n")
    print(f"Results: {out}\nBefore {shas['before']}\nAfter  {shas['after']}",flush=True)
    runs, resource_rows, sensor_rows = [], [], []
    # No current checkout modification. Only the script-owned worktrees are removed.
    with tempfile.TemporaryDirectory(prefix="minimonitor-ab-") as directory:
        work = pathlib.Path(directory)
        trees = {}
        try:
            env = dict(os.environ, MINIMONITOR_MCPU="apple-m4", MINIMONITOR_WERROR="1")
            for version, sha in shas.items():
                tree = work / version
                call(["git","-C",repo,"worktree","add","--detach",tree,sha])
                trees[version] = tree
                print(f"[BUILD] {version} — logs: {out / ('build-'+version+'.log')}",flush=True)
                with (out / ("build-"+version+".log")).open("w") as log:
                    call(["bash","build.sh"], cwd=tree, env=env, stdout=log, stderr=subprocess.STDOUT)
            compile_helpers(work, trees, out, bool(args.sensor_seconds), args.gpu_load)
            numer, denom = map(int, capture([work / "process_usage", "--timebase"]).split(","))
            if numer <= 0 or denom <= 0:
                raise RuntimeError("Invalid Mach timebase")
            meta["cpu_timebase"] = {"numer": numer, "denom": denom, "counter_unit": "nanoseconds"}
            (out/"metadata.json").write_text(json.dumps(meta,indent=2)+"\n")
            if not args.sensor_only:
                for profile in args.resource_loads:
                    for mode in args.modes:
                        for round_no in range(1,args.rounds+1):
                            order = ("before","after") if round_no%2 else ("after","before")
                            for version in order:
                                rows, run = app_run(version,mode,round_no,trees[version],
                                                    work/"process_usage",out,args,profile)
                                resource_rows.extend(rows)
                                runs.append(run)
                                csv_file(out/"resource_raw.csv",resource_rows)
                                csv_file(out/"resource_runs.csv",runs)
                                time.sleep(args.cooldown)
            if args.sensor_seconds:
                profiles = ["idle"]
                if args.load_workers:
                    profiles.append("cpu-load")
                if args.gpu_load:
                    profiles.append("gpu-load")
                if args.load_workers and args.gpu_load:
                    profiles.append("mixed")
                for profile in profiles:
                    time.sleep(args.cooldown)
                    sensor_rows.extend(sensor_phase(profile,work,out,args))
            report(out,meta,runs,sensor_rows)
        finally:
            for tree in reversed(list(trees.values())):
                removal = subprocess.run(["git","-C",str(repo),"worktree","remove","--force",str(tree)])
                if removal.returncode != 0:
                    print(f"WARNING: temporary worktree cleanup failed for {tree}; inspect git worktree list.",
                          file=sys.stderr)
    print("Done. Installed MiniMonitor was not replaced.")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nInterrupted. Partial CSV/log files are preserved.", file=sys.stderr)
        sys.exit(130)
    except (RuntimeError, OSError, subprocess.CalledProcessError, ValueError) as exc:
        print(f"ERROR: {exc}\nCheck results directory logs (if one was created).",file=sys.stderr)
        sys.exit(1)
