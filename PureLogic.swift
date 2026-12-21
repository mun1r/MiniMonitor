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

/// Bounded, trimmed diagnostic text for a tooltip; nil when empty.
func boundedDetail(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return String(trimmed.prefix(200))
}

// MARK: - Thermal accent decision

/// Power accent from Apple's official thermal state, never wattage.
/// Raw values match ProcessInfo.ThermalState (nominal 0, fair 1,
/// serious 2, critical 3); unknown values are neutral, and unavailable
/// power is secondary neutral even when the machine is hot.
enum ThermalAccent: Equatable {
    case neutral
    case secondaryNeutral
    case warn
    case hot
}

func thermalAccent(available: Bool, thermalRawValue: Int) -> ThermalAccent {
    guard available else { return .secondaryNeutral }
    switch thermalRawValue {
    case 1: return .warn
    case 2, 3: return .hot
    default: return .neutral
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

/// Index of the first finite point, or nil for an all-gap history.
/// Placeholder tracks are based on this, never on the raw sample count,
/// so unmeasured history cannot look like measured zero.
func firstFiniteIndex(_ values: [Double]) -> Int? {
    values.firstIndex(where: { $0.isFinite })
}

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
func chartCeiling(values: [Double], floor: Double) -> Double {
    let maximum = values.filter { $0.isFinite }.max() ?? 0
    return max(floor, maximum) * 1.12
}

func ceilingLabel(_ formatted: String) -> String {
    "≤" + formatted
}

// MARK: - One-line overview row text
//
// The overview Network/Power rows are single-line like Storage: normal
// secondary detail (Eth/Wi-Fi summary, fan RPM, thermal Normal) lives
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

/// Visible one-line Power value beside the fixed "Power" title:
/// source-labeled watts, honest "--W" when unavailable, and the
/// thermal label appended only when it is not nominal (raw 0), so
/// Fair/Serious/Critical/Unknown stay visible without opening detail.
func overviewPowerText(available: Bool,
                       sourceLabel: String,
                       wattsText: String,
                       thermalRawValue: Int,
                       thermalLabel: String) -> String {
    let base = available ? "\(sourceLabel) \(wattsText)" : "--W"
    guard thermalRawValue != 0 else { return base }
    return "\(base) · \(thermalLabel)"
}

// MARK: - Overview System value columns
//
// The CPU/GPU/Memory rows share a fixed-width, left-aligned primary
// label (percent or used GB, anchored at the same x as the values
// in the rows below) followed by a secondary label (separator +
// temperature, or slash + total) starting at a fixed x, so the
// separator, temperature, and slash share one column regardless
// of digit count. Alignment is done by the label frames, never by
// padding spaces, and the accessibility text stays natural.

struct OverviewValueParts: Equatable {
    let primary: String
    let secondary: String
    let accessibility: String
}

/// CPU/GPU overview value: percent primary, "· temp" secondary.
/// Percent is clamped to the 0...100 the fixed primary column is
/// sized for; a missing/non-finite temperature leaves the secondary
/// empty without moving the primary. Unavailable is an honest N/A
/// in the same primary column.
func overviewPercentValue(available: Bool,
                          percent: Double,
                          tempC: Double?) -> OverviewValueParts {
    guard available, percent.isFinite else {
        return OverviewValueParts(primary: "N/A", secondary: "",
                                  accessibility: "N/A")
    }
    let primary = format("%.0f%%", min(100, max(0, percent)))
    guard let tempC, tempC.isFinite else {
        return OverviewValueParts(primary: primary, secondary: "",
                                  accessibility: primary)
    }
    let secondary = format("· %.0f°C", tempC)
    return OverviewValueParts(primary: primary, secondary: secondary,
                              accessibility: "\(primary) \(secondary)")
}

/// Memory overview value: used GB primary (one decimal, in the
/// fixed left-aligned primary column), "/ total GB"
/// secondary starting at the same x as the CPU/GPU separator.
func overviewMemoryValue(available: Bool,
                         usedGB: Double,
                         totalGB: Double) -> OverviewValueParts {
    guard available, usedGB.isFinite, totalGB.isFinite else {
        return OverviewValueParts(primary: "N/A", secondary: "",
                                  accessibility: "N/A")
    }
    let primary = format("%.1f", max(0, usedGB))
    let secondary = format("/ %.0f GB", totalGB)
    return OverviewValueParts(primary: primary, secondary: secondary,
                              accessibility: "\(primary) \(secondary)")
}
