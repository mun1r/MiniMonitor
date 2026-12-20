import Foundation

// MARK: - C snapshot interop
//
// The sampler core stays in C (SystemMonitor.c): it is the hot path, it is
// already audited, and a Swift port would mostly be unsafe-pointer plumbing
// around IOKit, libproc and the private IOHID temperature API. Everything
// above it is Swift. This file is the whole seam between the two: the C
// struct's fixed-size arrays import into Swift as tuples, so they are
// converted to ordinary Swift values here and nowhere else.

extension MMMonitorSnapshot {
    var netInterfaceName: String { cString(netInterface) }
    var netIPAddressText: String { cString(netIPAddress) }
    var wifiInterfaceName: String { cString(wifiInterface) }
    var ethInterfaceName: String { cString(ethInterface) }
    var ethIPAddressText: String { cString(ethIPAddress) }
    var wifiIPAddressText: String { cString(wifiIPAddress) }

    var cpuPoints: [Double] { doubles(cpuHistory, count: cpuHistoryCount) }
    var cpuCorePoints: [Double] { doubles(cpuCorePercent, count: cpuCoreCount) }
    var gpuPoints: [Double] { doubles(gpuHistory, count: gpuHistoryCount) }
    var memPoints: [Double] { doubles(memHistory, count: memHistoryCount) }
    var netPoints: [Double] { doubles(netHistory, count: netHistoryCount) }
    var wifiPoints: [Double] { doubles(wifiHistory, count: wifiHistoryCount) }

    var topCPUProcesses: [MMProcessItem] { processes(topCPU, count: topCPUCount) }
    var topRAMProcesses: [MMProcessItem] { processes(topRAM, count: topRAMCount) }

    var memoryPressureText: String {
        guard let label = mm_memory_pressure_label(memoryPressure) else { return "Normal" }
        return String(cString: label)
    }

    var wifiQualityText: String {
        guard let label = mm_wifi_quality_label(wifiPowerOn, wifiConnected, wifiRSSI) else {
            return "Disconnected"
        }
        return String(cString: label)
    }
}

extension MMProcessItem {
    var processName: String { cString(name) }
}

/// A C `char[N]` field (imported as a tuple of CChar) as a Swift String,
/// bounded to `MemoryLayout<T>.size` even if the buffer lacks a NUL byte.
private func cString<T>(_ tuple: T) -> String {
    var tuple = tuple
    return withUnsafeBytes(of: &tuple) { raw in
        let length = raw.firstIndex(of: 0) ?? raw.count
        return String(decoding: raw[..<length], as: UTF8.self)
    }
}

/// A C `double[N]` history field (imported as a tuple) as a Swift array.
private func doubles<T>(_ tuple: T, count: Int32) -> [Double] {
    let capacity = MemoryLayout<T>.size / MemoryLayout<Double>.size
    let count = max(0, min(Int(count), capacity))
    guard count > 0 else { return [] }
    var tuple = tuple
    return withUnsafePointer(to: &tuple) { pointer in
        pointer.withMemoryRebound(to: Double.self, capacity: count) {
            Array(UnsafeBufferPointer(start: $0, count: count))
        }
    }
}

/// A C `MMProcessItem[N]` field (imported as a tuple) as a Swift array.
private func processes<T>(_ tuple: T, count: Int32) -> [MMProcessItem] {
    let capacity = MemoryLayout<T>.size / MemoryLayout<MMProcessItem>.size
    let count = max(0, min(Int(count), capacity))
    guard count > 0 else { return [] }
    var tuple = tuple
    return withUnsafePointer(to: &tuple) { pointer in
        pointer.withMemoryRebound(to: MMProcessItem.self, capacity: count) {
            Array(UnsafeBufferPointer(start: $0, count: count))
        }
    }
}

// MARK: - C formatters (single source of truth for rate/memory strings)

func formatRate(_ bytesPerSecond: Double) -> String {
    let safe = (bytesPerSecond.isFinite && bytesPerSecond > 0) ? bytesPerSecond : 0
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_rate(safe, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
}

/// Negotiated link speed (ifi_baudrate, bits/s) as "1 Gbps" / "2.5 Gbps" /
/// "100 Mbps".
func formatLinkSpeed(_ bitsPerSecond: Double) -> String {
    guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return "-" }
    if bitsPerSecond >= 1_000_000_000 {
        let gbps = bitsPerSecond / 1_000_000_000
        return gbps == gbps.rounded() ? format("%.0f Gbps", gbps) : format("%.1f Gbps", gbps)
    }
    if bitsPerSecond >= 1_000_000 {
        return format("%.0f Mbps", bitsPerSecond / 1_000_000)
    }
    if bitsPerSecond >= 1_000 {
        return format("%.0f Kbps", bitsPerSecond / 1_000)
    }
    return format("%.0f bps", bitsPerSecond)
}

func formatProcessMemory(_ megabytes: Double) -> String {
    let safe = (megabytes.isFinite && megabytes > 0) ? megabytes : 0
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_proc_mem(safe, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
}

// MARK: - Formatting helpers

private let posixLocale = Locale(identifier: "en_US_POSIX")

/// printf-style formatting with a fixed decimal separator, matching the
/// snprintf output of the Objective-C version regardless of user locale.
func format(_ format: String, _ arguments: CVarArg...) -> String {
    String(format: format, locale: posixLocale, arguments: arguments)
}

// MARK: - Thread-safe flag

/// A Bool that is written on the main thread and read on the sampler queue.
/// Read once per sample tick, so a plain lock costs nothing measurable.
final class AtomicFlag {
    private var storage = false
    private let lock = NSLock()

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
