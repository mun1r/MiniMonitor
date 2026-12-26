import Foundation

// MARK: - Pure Swift seams (unit-tested by tests/test_pure.swift)
//
// Foundation-only decisions extracted from the AppKit files so they can
// run in a standalone test binary on Khan's Mac. AppKit types stay in
// the callers: Theme maps ThermalAccent to NSColor, Dashboard extracts
// modifier booleans from NSEvent, Views converts indices to coordinates.

/// printf-style formatting with a fixed decimal separator, matching the
/// snprintf output of the C formatters regardless of user locale.
private let posixLocale = Locale(identifier: "en_US_POSIX")

func format(_ format: String, _ arguments: CVarArg...) -> String {
    String(format: format, locale: posixLocale, arguments: arguments)
}

/// A Bool written on the main thread and read on the sampler queue.
/// Read once per sample tick, so a plain lock costs nothing measurable.
final class AtomicFlag {
    private var storage = false
    private var revision: UInt64 = 0
    private let lock = NSLock()

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            if storage != newValue {
                storage = newValue
                revision &+= 1
            }
            lock.unlock()
        }
    }

    /// Capture both values under one lock for stale-page completion guards.
    var state: (visible: Bool, revision: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (storage, revision)
    }
}

/// A C fixed-size array field (imported as a tuple) as a Swift array,
/// bounded to the tuple's capacity even if the count is corrupt.
func tupleElements<T, Element>(_ tuple: T, count: Int32) -> [Element] {
    let capacity = MemoryLayout<T>.size / MemoryLayout<Element>.size
    let count = max(0, min(Int(count), capacity))
    guard count > 0 else { return [] }
    var tuple = tuple
    return withUnsafePointer(to: &tuple) { pointer in
        pointer.withMemoryRebound(to: Element.self, capacity: count) {
            Array(UnsafeBufferPointer(start: $0, count: count))
        }
    }
}

/// A C `char[N]` field (imported as a tuple of CChar) as a Swift String,
/// bounded to `MemoryLayout<T>.size` even if the buffer lacks a NUL byte.
func cString<T>(_ tuple: T) -> String {
    var tuple = tuple
    return withUnsafeBytes(of: &tuple) { raw in
        let length = raw.firstIndex(of: 0) ?? raw.count
        return String(decoding: raw[..<length], as: UTF8.self)
    }
}

// MARK: - networkQuality JSON classification inputs

/// A JSON field that is present and not null.
func jsonValuePresent(_ value: Any?) -> Bool {
    guard let value else { return false }
    return !(value is NSNull)
}

/// A JSON number as Double, rejecting booleans (which bridge to
/// NSNumber), strings, null, and missing values.
func jsonNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber else { return nil }
    #if canImport(Darwin)
    guard CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else {
        return nil
    }
    #else
    if value is Bool { return nil }
    #endif
    return number.doubleValue
}

/// Whether networkQuality's error fields prove a failed test. A numeric
/// zero code with no domain text is the benign "no error" spelling some
/// JSON emitters use; any nonzero/non-numeric code or non-empty domain
/// is a failure even when the process exits 0.
func jsonErrorFieldsProveFailure(code: Any?, domain: Any?) -> Bool {
    if let domainText = domain as? String,
       !domainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return true
    }
    if jsonValuePresent(domain), !(domain is String) {
        return true
    }
    guard jsonValuePresent(code) else { return false }
    guard let number = jsonNumber(code) else { return true }
    return number != 0
}

/// A BSD interface name from JSON, or nil when it is not a plausible
/// interface name (never guess a friendly label for junk input).
func sanitizedInterfaceName(_ value: Any?) -> String? {
    guard let raw = value as? String else { return nil }
    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 32,
          name.allSatisfy({ $0.isLetter || $0.isNumber ||
                            $0 == "_" || $0 == "-" || $0 == "." })
    else { return nil }
    return name
}

/// Bounded, trimmed diagnostic text for accessibility help; nil when empty.
func boundedDetail(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return String(trimmed.prefix(200))
}

struct SpeedLatencySummary: Equatable {
    /// Compact millisecond readout for the speed-test result line:
    /// "+18 ms" (bufferbloat delta over idle RTT) when `base_rtt` is
    /// present, or "71 ms" (loaded RTT) when idle RTT is absent.
    let compact: String
    /// Accessibility-help breakdown naming idle/loaded RTT, bufferbloat delta,
    /// and RPM so the compact number is always verifiable.
    let detail: String
}

/// Derives loaded latency and bufferbloat delta in milliseconds from
/// `networkQuality -c` responsiveness (RPM) and optional `base_rtt` (ms).
/// Returns nil when no valid positive responsiveness reading is present.
func speedLatencySummary(responsivenessRPM: Double?,
                         dlResponsivenessRPM: Double? = nil,
                         ulResponsivenessRPM: Double? = nil,
                         baseRttMs: Double?) -> SpeedLatencySummary? {
    func validRPM(_ v: Double?) -> Double? {
        guard let v, v.isFinite, v >= 1.0, v <= 1_000_000.0 else { return nil }
        return v
    }
    let rpm: Double
    if let primary = validRPM(responsivenessRPM) {
        rpm = primary
    } else {
        let dir = [validRPM(dlResponsivenessRPM), validRPM(ulResponsivenessRPM)]
            .compactMap { $0 }
        guard let worst = dir.min() else { return nil }
        rpm = worst
    }
    let loadedMs = 60_000.0 / rpm
    guard loadedMs.isFinite else { return nil }

    if let base = baseRttMs, base.isFinite, base >= 0, base <= 60_000.0 {
        let deltaMs = max(0.0, loadedMs - base)
        return SpeedLatencySummary(
            compact: format("+%.0f ms", deltaMs),
            detail: format("Idle %.0f ms \u{00B7} Loaded %.0f ms (+%.0f ms bufferbloat \u{00B7} %.0f RPM)",
                           base, loadedMs, deltaMs, rpm))
    }
    return SpeedLatencySummary(
        compact: format("%.0f ms", loadedMs),
        detail: format("Loaded %.0f ms (%.0f RPM)", loadedMs, rpm))
}

// MARK: - Popover geometry stability

/// Height applied to the popover while one page stays open. Refresh
/// ticks may grow it when content genuinely needs more room, but a
/// smaller fitting measurement never shrinks it again until a page
/// change or another structural reset. That breaks the grow/shrink
/// oscillation that made the whole popover jitter every refresh.
func stablePopoverHeight(current: Double, measured: Double,
                         reset: Bool) -> Double {
    reset || current <= 0 ? measured : max(current, measured)
}

// MARK: - Number formatting rules
//
// Overview is the glanceable surface: integer percents, one-decimal
// memory. Detail pages are the precise surface: one-decimal percents
// for CPU, two-decimal memory. Units always carry a
// space ("3.2 W") on both surfaces, and accessibility values use
// these same strings so VoiceOver never disagrees with the screen.

func percentText(_ value: Double, detail: Bool) -> String {
    detail ? format("%.1f%%", value) : format("%.0f%%", value)
}

func memoryText(usedGB: Double, totalGB: Double, detail: Bool) -> String {
    detail
        ? format("%.2f / %.0f GB", usedGB, totalGB)
        : format("%.1f / %.0f GB", usedGB, totalGB)
}

/// Memory counters are binary-divided values, preserving the app's
/// GB/MB/KB display convention (storage capacity is decimal GB).
/// Zero prints as "0 bytes", matching macOS Activity Monitor.
func memoryAmountText(_ gb: Double) -> String {
    guard gb.isFinite, gb >= 0 else { return "N/A" }
    if gb == 0 { return "0 bytes" }
    if gb >= 1 { return format("%.2f GB", gb) }
    if gb >= 1.0 / 1024 { return format("%.1f MB", gb * 1024) }
    return format("%.2f KB", gb * 1024 * 1024)
}

/// Header for the CPU per-core bar strip, naming Apple silicon E/P
/// clusters when both perflevels sum to the logical core count.
func cpuCoreClusterHeader(totalCores: Int,
                          efficiencyCores: Int,
                          performanceCores: Int) -> String {
    guard totalCores > 0 else { return "Per-Core Usage" }
    if efficiencyCores > 0,
       performanceCores > 0,
       efficiencyCores + performanceCores == totalCores {
        return "Per-Core Usage (\(efficiencyCores)E \u{00B7} \(performanceCores)P)"
    }
    return "Per-Core Usage (\(totalCores) cores)"
}

/// Compact decimal storage size for external-volume rows.
func compactStorageSizeText(_ gb: Double) -> String {
    guard gb.isFinite, gb >= 0 else { return "N/A" }
    if gb >= 999.5 {
        return format("%.1f TB", gb / 1000.0)
    }
    return format("%.0f GB", gb)
}

func wattsText(_ watts: Double) -> String {
    format("%.1f W", watts)
}

/// Visible Power-history subtitle: the chart's top-right span label
/// already names the ~5-6 min window, so the subtitle only names
/// the locked source. The full label stays for accessibility.
func powerHistoryVisibleLabel(_ fullLabel: String) -> String {
    if fullLabel.contains("SoC package") { return "History \u{00B7} SoC package" }
    if fullLabel.contains("System") { return "History \u{00B7} System" }
    return "History \u{00B7} unavailable"
}

// MARK: - Thermal state (Apple silicon)

/// Power accent from Apple's official thermal state, never wattage.
/// Raw values match ProcessInfo.ThermalState (nominal 0, fair 1,
/// serious 2, critical 3); unknown values are neutral.
enum ThermalAccent: Equatable {
    case neutral
    case secondaryNeutral
    case warn
    case serious
    case hot
}

func thermalAccent(available: Bool, thermalRawValue: Int) -> ThermalAccent {
    guard available else { return .secondaryNeutral }
    switch thermalRawValue {
    case 0: return .neutral
    case 1: return .warn
    case 2: return .serious
    case 3: return .hot
    default: return .neutral
    }
}

/// Explain macOS-reported thermal states, not measured clock speeds,
/// device temperatures or guaranteed performance.
func thermalStateDescription(_ rawValue: Int) -> String {
    switch rawValue {
    case 0:
        return "Thermal conditions are within normal limits."
    case 1:
        return "Slightly elevated thermal conditions. Performance management may occur."
    case 2:
        return "High thermal state. Performance may be reduced to manage heat."
    case 3:
        return "Critical thermal state. Performance may be significantly affected; let the Mac cool down."
    default:
        return "Thermal state is currently unavailable from macOS."
    }
}

// MARK: - Cmd+[ Back shortcut

/// Cmd+[ with Caps Lock / Function ignored (the caller simply does not
/// pass those flags), while Shift/Option/Control still reject it so
/// Cmd+Shift+[ and friends keep their own meanings.
func isBackShortcut(command: Bool, shift: Bool, option: Bool,
                    control: Bool, characters: String?) -> Bool {
    command && !shift && !option && !control && characters == "["
}

// MARK: - Chart history helpers

/// Equality that treats NaN == NaN, so an unchanged all-gap history
/// does not trigger a redraw every tick.
func historyValuesEqual(_ lhs: [Double], _ rhs: [Double]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for (a, b) in zip(lhs, rhs) {
        if a == b { continue }
        if a.isNaN && b.isNaN { continue }
        return false
    }
    return true
}

/// Autoscale ceiling for a chart: headroom above the finite maximum,
/// never below the floor. The label is a ceiling ("≤…"), not a peak.
/// One pass, no filtered copy of the history.
func chartCeiling(values: [Double], floor: Double) -> Double {
    var maximum = 0.0
    for value in values where value.isFinite && value > maximum {
        maximum = value
    }
    return max(floor, maximum) * 1.12
}

/// Two-series ceiling (DualSparkline) without concatenating the two
/// histories into a temporary array on every draw.
func chartCeiling(primary: [Double], secondary: [Double],
                  floor: Double) -> Double {
    var maximum = 0.0
    for value in primary where value.isFinite && value > maximum {
        maximum = value
    }
    for value in secondary where value.isFinite && value > maximum {
        maximum = value
    }
    return max(floor, maximum) * 1.12
}

/// One plotted history point: original sample index (for per-point
/// colors and stable time spacing) plus plot coordinates. Views
/// converts to CGPoint; keeping Double here keeps this seam
/// Foundation-only and unit-testable.
struct ChartPlotPoint: Equatable {
    let index: Int
    let x: Double
    let y: Double
}

/// A history laid out for drawing in a single traversal: every
/// finite point in one flat array, with `segmentStarts` marking
/// where each contiguous run begins (a non-finite sample ends the
/// current run, so gaps are never connected across). Segment k is
/// `points[segmentStarts[k] ..< (next start or points.count)]`.
/// This replaces the previous nested `[[CGPoint]]` constructions
/// (and SparklineView's second, indexed traversal of the same
/// data) with one pass and two flat allocations.
struct ChartPlot: Equatable {
    let points: [ChartPlotPoint]
    let segmentStarts: [Int]

    /// End offset (exclusive) of the segment starting at
    /// `segmentStarts[segment]`.
    func segmentEnd(_ segment: Int) -> Int {
        segment + 1 < segmentStarts.count
            ? segmentStarts[segment + 1] : points.count
    }
}

/// Lay out `values` right-aligned at `plotRight`, one `step` per
/// sample, normalized against `maxValue` and clamped to the plot.
/// A single sample sits on the live edge. Non-finite values split
/// segments; they never become points.
func chartPlot(values: [Double], maxValue: Double, plotRight: Double,
               step: Double, padBottom: Double,
               usableHeight: Double) -> ChartPlot {
    var points: [ChartPlotPoint] = []
    points.reserveCapacity(values.count)
    var segmentStarts: [Int] = []
    var inSegment = false
    for (index, value) in values.enumerated() {
        guard value.isFinite else {
            inSegment = false
            continue
        }
        if !inSegment {
            segmentStarts.append(points.count)
            inSegment = true
        }
        let norm = min(max(value / maxValue, 0), 1)
        let x = values.count == 1
            ? plotRight
            : plotRight - Double(values.count - 1 - index) * step
        points.append(ChartPlotPoint(
            index: index, x: x, y: padBottom + norm * usableHeight))
    }
    return ChartPlot(points: points, segmentStarts: segmentStarts)
}

func ceilingLabel(_ formatted: String) -> String {
    "≤" + formatted
}

// MARK: - Menu bar (thermal-state colored icon)

/// Icon-only status-item width: the symbol's own width rounded up
/// plus 2 pt of padding per side, instead of a fixed 26 pt slot.
func iconOnlyMenuBarWidth(symbolWidth: Double?) -> Double {
    guard let symbolWidth, symbolWidth.isFinite, symbolWidth > 0 else {
        return 26
    }
    return ceil(symbolWidth) + 4
}

enum ThermalIconLevel: Equatable {
    case nominal
    case fair
    case serious
    case critical
    case unknown
}

func thermalIconLevel(rawValue: Int) -> ThermalIconLevel {
    switch rawValue {
    case 0: return .nominal
    case 1: return .fair
    case 2: return .serious
    case 3: return .critical
    default: return .unknown
    }
}

/// Keep the ECG in standard mode. The macOS color-independent setting
/// uses different silhouettes for every level, with no width or text change.
func thermalIconSymbolName(rawValue: Int, differentiateWithoutColor: Bool) -> String {
    guard differentiateWithoutColor else { return "waveform.path.ecg" }
    switch thermalIconLevel(rawValue: rawValue) {
    case .nominal: return "waveform.path.ecg"
    case .fair: return "thermometer.medium"
    case .serious: return "thermometer.sun"
    case .critical: return "exclamationmark.triangle.fill"
    case .unknown: return "questionmark.circle"
    }
}

/// Keep the menu bar icon monochrome (template) when Nominal so it stays
/// non-intrusive; tint only when thermal state rises above Nominal.
func menuBarThermalIconIsTemplate(rawValue: Int) -> Bool {
    thermalIconLevel(rawValue: rawValue) == .nominal
}

enum CPUCoreCluster: Equatable {
    case efficiency
    case performance
}

struct CPUCoreClusterLayout: Equatable {
    let orderedIndices: [Int]
    let efficiencyCount: Int
    let performanceCount: Int
}

/// Group logical core indices with efficiency cores first (ascending),
/// then performance cores (ascending). Returns nil unless hardware-reported
/// cluster metadata matches totalCores and contains both E and P clusters.
func cpuCoreClusterLayout(clusters: [CPUCoreCluster], totalCores: Int) -> CPUCoreClusterLayout? {
    guard totalCores > 0, clusters.count == totalCores else { return nil }
    var efficiency: [Int] = []
    var performance: [Int] = []
    for (index, cluster) in clusters.enumerated() {
        switch cluster {
        case .efficiency: efficiency.append(index)
        case .performance: performance.append(index)
        }
    }
    guard !efficiency.isEmpty, !performance.isEmpty else { return nil }
    return CPUCoreClusterLayout(
        orderedIndices: efficiency + performance,
        efficiencyCount: efficiency.count,
        performanceCount: performance.count)
}

func memoryProcessGroupTitle(name: String, processCount: Int32) -> String {
    processCount > 1 ? "\(name) (\(processCount))" : name
}


// MARK: - One-line overview row text
//
// The overview Network/Thermal rows are single-line like Storage: normal
// secondary detail (Eth/Wi-Fi summary, power source label) lives
// on the detail pages and in the rows' accessibility values. Abnormal
// states stay visible in the row itself, in concise wording audited
// against the 286 pt popover (icon + 56 pt title + chevron leaves
// ~197 pt for the value at 12 pt semibold).

/// Short overview wording for a network rate-unavailable reason.
/// Raw values match MM_NETWORK_REASON_* in SystemMonitor.h; the full
/// proven wording remains available via mm_network_unavailable_label
/// for detail/accessibility text.
func overviewNetworkRateReason(_ reasonRawValue: Int32) -> String {
    switch reasonRawValue {
    case 1: return "new baseline"
    case 2: return "interfaces changed"
    case 3: return "counter reset"
    case 4: return "sample too soon"
    case 5: return "sample gap"
    case 6: return "counter scan failed"
    case 7: return "no active interface"
    default: return "unavailable"
    }
}

/// Visible one-line Network value. Normal state is just the rates;
/// counter/rate/address/connection problems replace or qualify them
/// so an abnormal state is never silently hidden by removing the
/// old secondary line. `rateText` is preformatted by the caller.
func overviewNetworkText(countersAvailable: Bool,
                         rateAvailable: Bool,
                         rateReasonRawValue: Int32,
                         rateText: String,
                         addressLookupAvailable: Bool,
                         hasIPv4: Bool,
                         hasConnection: Bool,
                         wifiPowerOn: Bool) -> String {
    // Connection/address problem, in the old secondary line's
    // precedence: lookup failure first, then no IPv4, then no
    // Ethernet/Wi-Fi at all (distinguishing Wi-Fi off).
    let issue: String?
    let shortIssue: String?
    if !addressLookupAvailable {
        issue = "Address lookup failed"
        shortIssue = "address failed"
    } else if !hasIPv4 {
        issue = "No IPv4 address"
        shortIssue = "no IPv4"
    } else if !hasConnection {
        issue = wifiPowerOn ? "No Ethernet or Wi-Fi"
                            : "Wi-Fi off · no Ethernet"
        shortIssue = wifiPowerOn ? "no connection" : "Wi-Fi/Ethernet off"
    } else {
        issue = nil
        shortIssue = nil
    }

    if !countersAvailable {
        // Only an enumeration failure plus a failed lookup may claim
        // both; a wake/baseline state has not proven either failure.
        if rateReasonRawValue == 6 && !addressLookupAvailable {
            return "N/A · scan/address failed"
        }
        return "N/A · \(overviewNetworkRateReason(rateReasonRawValue))"
    }
    if !rateAvailable {
        if let shortIssue {
            return "Rate N/A · \(shortIssue)"
        }
        return "Rate N/A · \(overviewNetworkRateReason(rateReasonRawValue))"
    }
    if let issue {
        return issue
    }
    return rateText
}

/// Pair the thermal state with watts and the actual power source. SoC
/// package power and system power are different quantities.
func overviewThermalPowerText(thermalLabel: String,
                              powerAvailable: Bool,
                              powerLabel: String,
                              wattsText: String) -> String {
    guard powerAvailable else { return "\(thermalLabel) · -- W" }
    return "\(thermalLabel) · \(powerLabel) \(wattsText)"
}
