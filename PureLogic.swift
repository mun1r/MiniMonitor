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
