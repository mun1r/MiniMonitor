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
    var ethIPAddressText: String { cString(ethIPAddress) }
    var wifiIPAddressText: String { cString(wifiIPAddress) }
    /// BSD name of the best Ethernet interface, empty when none is up
    /// (the sampler writes "-" as its no-interface sentinel).
    var ethInterfaceText: String {
        let name = cString(ethInterface)
        return ethConnected && name != "-" ? name : ""
    }
    /// BSD name of the Wi-Fi interface, empty when not connected, so a
    /// speed-test interface is only given a friendly label on a match
    /// with a currently connected interface.
    var wifiInterfaceText: String {
        wifiConnected ? cString(wifiInterface) : ""
    }
    var diskVolumeName: String {
        let name = cString(diskName)
        return name.isEmpty ? "Macintosh HD" : name
    }
    /// Root-volume format description; empty when unknown (badge omitted).
    var diskFormatText: String { cString(diskFormat) }
    /// Internal SSD model from SMART candidate metadata; never a serial.
    var smartModelText: String { cString(smartModel) }

    var cpuPoints: [Double] { doubles(cpuHistory, count: cpuHistoryCount) }
    var cpuCorePoints: [Double] { doubles(cpuCorePercent, count: cpuCoreCount) }
    var gpuPoints: [Double] { doubles(gpuHistory, count: gpuHistoryCount) }
    var memPoints: [Double] { doubles(memHistory, count: memHistoryCount) }
    var netInPoints: [Double] { doubles(netInHistory, count: netHistoryCount) }
    var netOutPoints: [Double] { doubles(netOutHistory, count: netHistoryCount) }
    var diskReadPoints: [Double] { doubles(diskReadHistory, count: diskIOHistoryCount) }
    var diskWritePoints: [Double] { doubles(diskWriteHistory, count: diskIOHistoryCount) }
    var powerPoints: [Double] { doubles(powerHistory, count: powerHistoryCount) }

    var topCPUProcesses: [MMProcessItem] { processes(topCPU, count: topCPUCount) }
    var topRAMProcesses: [MMProcessItem] { processes(topRAM, count: topRAMCount) }

    /// Shared headline-power presentation (source selection, label, and
    /// severity from the pure C logic in CoreHelpers.c). Menu bar,
    /// overview, and Power detail all render this same value so they
    /// cannot disagree about which source a wattage came from.
    var powerPresentation: PowerPresentation {
        PowerPresentation(mm_power_presentation(hasSmcSystemPower,
                                                smcSystemPowerW,
                                                hasSystemPower,
                                                systemPowerW))
    }

    /// Visible label for the power chart's locked source and span. This
    /// can differ from the current headline source while the locked
    /// history source is failing but has not yet relocked.
    var powerHistoryLabel: String {
        cLabel(mm_power_history_label(powerHistorySource))
    }

    /// "Plugged in" only when a positive adapter reading proves it;
    /// otherwise "Power unavailable" (never a claim about the plug).
    var adapterPowerLabel: String {
        cLabel(mm_adapter_power_label(hasAdapterPower))
    }

    var memoryPressureText: String {
        guard let label = mm_memory_pressure_label(memoryPressure) else { return "Normal" }
        return String(cString: label)
    }

    /// Single CPU temperature for overview/menu bar: the hotter of the P/E
    /// cluster hotspots (already trailing-mean smoothed in the sampler).
    /// Nil when neither cluster answered; deliberately no fallback to the
    /// SoC/PMU die value, which is not a CPU temperature.
    var cpuHotspotTempC: Double? {
        let values = [pCoreHotspot, eCoreHotspot]
            .filter { $0.available }
            .map { $0.celsius }
        return values.max()
    }
}

/// Swift view of the C `MMPowerPresentation`. Labels come from the same
/// pure C helpers the unit tests cover.
struct PowerPresentation {
    let available: Bool
    let source: Int32
    let watts: Double
    let severity: Int32

    init(_ presentation: MMPowerPresentation) {
        available = presentation.available
        source = presentation.source
        watts = presentation.watts
        severity = presentation.severity
    }

    /// "System" / "SoC" / "Power" (unavailable).
    var label: String { cLabel(mm_power_source_label(source)) }
    /// Compact menu-bar label: "Sys" / "SoC" / "Pwr" (unavailable).
    var compactLabel: String {
        cLabel(mm_power_source_compact_label(source))
    }
}

/// A non-null C label string as a Swift String (empty if ever null).
private func cLabel(_ pointer: UnsafePointer<CChar>?) -> String {
    guard let pointer else { return "" }
    return String(cString: pointer)
}

extension MMTempReading {
    /// "-- °C" when unavailable, never a fabricated 0.
    var tempText: String {
        available ? format("%.0f °C", celsius) : "-- °C"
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

/// Adaptive Mbps value (no unit) for networkQuality throughput in
/// bits/second: a positive value never formats as 0. See
/// mm_format_mbps_value in CoreHelpers.c for the exact bands.
func formatMbpsValue(_ bitsPerSecond: Double) -> String {
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_mbps_value(bitsPerSecond, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
}

func formatBytes(_ bytes: UInt64) -> String {
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_bytes(bytes, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
}

func formatUptime(_ seconds: TimeInterval) -> String {
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_uptime(seconds, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
}

/// Negotiated link speed (ifi_baudrate, bits/s) as "1 Gbps" / "2.5 Gbps" /
/// "100 Mbps".
func formatLinkSpeed(_ bitsPerSecond: Double) -> String {
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_link_speed(bitsPerSecond, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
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

/// Short proven reason for unavailable disk I/O/rate (pure C label).
func diskIOUnavailableLabel(_ reason: Int32) -> String {
    cLabel(mm_disk_io_unavailable_label(reason))
}

/// Short proven reason for unavailable internal-SSD SMART (pure C label).
func smartUnavailableLabel(_ reason: Int32) -> String {
    cLabel(mm_smart_unavailable_label(reason))
}

/// "just now" / "2 min ago" / "1 h ago" for a retained speed-test result.
func formatAge(_ ageSeconds: TimeInterval) -> String {
    var buffer = [CChar](repeating: 0, count: 64)
    mm_format_age(ageSeconds, &buffer, buffer.count)
    buffer[buffer.count - 1] = 0
    return String(cString: buffer)
}
