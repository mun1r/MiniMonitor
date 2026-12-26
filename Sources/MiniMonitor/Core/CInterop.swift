import Foundation

// MARK: - C snapshot interop
//
// The sampler core stays in C (SystemMonitor.c): it is the hot path, it is
// already audited, and a Swift port would mostly be unsafe-pointer plumbing
// around IOKit and the private IOReport/AppleSMC APIs. Everything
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
        return name.isEmpty ? "Unknown volume" : name
    }
    /// Root-volume format description; empty when unknown (badge omitted).
    var diskFormatText: String { cString(diskFormat) }
    /// Internal SSD model from SMART candidate metadata; never a serial.
    var smartModelText: String { cString(smartModel) }

    var cpuPoints: [Double] { tupleElements(cpuHistory, count: cpuHistoryCount) }
    var cpuCoreUsages: [Double] { tupleElements(cpuCoreUsage, count: cpuCoreCount) }
    var loadAverages: (Double, Double, Double)? {
        guard loadAvgAvailable else { return nil }
        return (loadAvg.0, loadAvg.1, loadAvg.2)
    }
    var topProcessList: [(pid: Int32, name: String, cpuPercent: Double)] {
        guard topProcessesAvailable else { return [] }
        let items: [MMTopProcess] = tupleElements(topProcesses, count: topProcessCount)
        return items.map { (pid: $0.pid, name: cString($0.name), cpuPercent: $0.cpuPercent) }
    }
    var memPoints: [Double] { tupleElements(memHistory, count: memHistoryCount) }
    var netInPoints: [Double] { tupleElements(netInHistory, count: netHistoryCount) }
    var netOutPoints: [Double] { tupleElements(netOutHistory, count: netHistoryCount) }
    var diskReadPoints: [Double] { tupleElements(diskReadHistory, count: diskIOHistoryCount) }
    var diskWritePoints: [Double] { tupleElements(diskWriteHistory, count: diskIOHistoryCount) }
    var powerPoints: [Double] { tupleElements(powerHistory, count: powerHistoryCount) }
    var topMemProcessList: [(pid: Int32, name: String, footprintBytes: UInt64, processCount: Int32)] {
        guard topMemProcessesAvailable else { return [] }
        let items: [MMTopMemProcess] = tupleElements(topMemProcesses, count: topMemProcessCount)
        return items.map {
            (pid: $0.pid, name: cString($0.name),
             footprintBytes: $0.footprintBytes, processCount: $0.processCount)
        }
    }
    var externalVolumeList: [(name: String, totalGB: Double, availableGB: Double, usedPercent: Double)] {
        let items: [MMExternalVolume] = tupleElements(externalVolumes, count: externalVolumeCount)
        return items.map {
            (name: cString($0.name),
             totalGB: $0.totalGB,
             availableGB: $0.availableGB,
             usedPercent: $0.usedPercent)
        }
    }
    /// ThermalState raw value per power-history point (-1 = gap).
    var powerThermalStates: [Int32] {
        tupleElements(powerHistoryThermalStates, count: powerHistoryCount)
    }

    /// Shared headline-power presentation (source selection and label
    /// from the pure C logic in PowerHelpers.c). Overview and Thermal & Power
    /// detail render this same value so they cannot disagree.
    var powerPresentation: PowerPresentation {
        PowerPresentation(mm_power_presentation(hasSmcSystemPower,
                                                smcSystemPowerW,
                                                hasSoCPackagePower,
                                                socPackagePowerW))
    }

    /// Visible label for the power chart's locked source and span.
    var powerHistoryLabel: String {
        cLabel(mm_power_history_label(powerHistorySource))
    }

    /// "Connected" only when a positive adapter reading proves it;
    /// otherwise "Power unavailable".
    var adapterPowerLabel: String {
        cLabel(mm_adapter_power_label(hasAdapterPower))
    }

    var memoryPressureText: String {
        guard let label = mm_memory_pressure_label(memoryPressure) else {
            return "Unknown"
        }
        return String(cString: label)
    }
}

/// Swift view of the C `MMPowerPresentation`. Labels come from the same
/// pure C helpers the unit tests cover.
struct PowerPresentation {
    let available: Bool
    let source: Int32
    let watts: Double

    init(_ presentation: MMPowerPresentation) {
        available = presentation.available
        source = presentation.source
        watts = presentation.watts
    }

    /// "System" / "SoC" / "Power" (unavailable).
    var label: String { cLabel(mm_power_source_label(source)) }
}

/// A non-null C label string as a Swift String (empty if ever null).
private func cLabel(_ pointer: UnsafePointer<CChar>?) -> String {
    guard let pointer else { return "" }
    return String(cString: pointer)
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

/// Short proven reason for unavailable network rate (pure C label).
func networkUnavailableLabel(_ reason: Int32) -> String {
    cLabel(mm_network_unavailable_label(reason))
}
