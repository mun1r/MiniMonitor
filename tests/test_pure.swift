import Foundation

// Standalone pure-logic tests, compiled with PureLogic.swift by
// tests/run_tests.sh. Custom harness instead of assert() so -O cannot
// turn failures into no-ops; any failure exits nonzero via fatalError.
@main
enum PureTests {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        if !condition {
            failures += 1
            print("FAIL: \(name)")
        }
    }

    static func main() {
        // JSON number type rejection: bool/string/null/missing rejected.
        check(jsonNumber(NSNumber(value: 42.5)) == 42.5, "json number accepted")
        check(jsonNumber(NSNumber(value: true)) == nil, "json bool rejected")
        check(jsonNumber("42") == nil, "json string rejected")
        check(jsonNumber(NSNull()) == nil, "json null rejected")
        check(jsonNumber(nil) == nil, "json missing rejected")
        check(!jsonValuePresent(nil), "missing field absent")
        check(!jsonValuePresent(NSNull()), "null field absent")
        check(jsonValuePresent(NSNumber(value: 0)), "zero field present")

        // Benign error fields: code 0 + no domain is not a failure;
        // anything else present is.
        check(!jsonErrorFieldsProveFailure(code: nil, domain: nil),
              "no error fields ok")
        check(!jsonErrorFieldsProveFailure(code: NSNumber(value: 0),
                                           domain: NSNull()),
              "error_code 0 benign")
        check(!jsonErrorFieldsProveFailure(code: NSNumber(value: 0),
                                           domain: "  "),
              "error_code 0 blank domain benign")
        check(jsonErrorFieldsProveFailure(code: NSNumber(value: -1009),
                                          domain: nil),
              "nonzero error_code fails")
        check(jsonErrorFieldsProveFailure(code: "boom", domain: nil),
              "string error_code fails")
        check(jsonErrorFieldsProveFailure(code: NSNumber(value: 0),
                                          domain: "NSURLErrorDomain"),
              "error_domain fails")

        // Interface-name sanitizing.
        check(sanitizedInterfaceName("en0") == "en0", "iface en0")
        check(sanitizedInterfaceName(" en1 ") == "en1", "iface trimmed")
        check(sanitizedInterfaceName("en/0") == nil, "iface slash rejected")
        check(sanitizedInterfaceName("") == nil, "iface empty rejected")
        check(sanitizedInterfaceName(String(repeating: "a", count: 33)) == nil,
              "iface too long rejected")
        check(sanitizedInterfaceName(NSNumber(value: 3)) == nil,
              "iface non-string rejected")
        check(boundedDetail("  hello  ") == "hello", "detail trimmed")
        check(boundedDetail("   ") == nil, "detail blank nil")
        check(boundedDetail(String(repeating: "x", count: 300))?.count == 200,
              "detail bounded")

        // Thermal accent: unavailable overrides critical; unknown neutral.
        check(thermalAccent(available: true, thermalRawValue: 0) == .neutral,
              "thermal nominal neutral")
        check(thermalAccent(available: true, thermalRawValue: 1) == .warn,
              "thermal fair warn")
        check(thermalAccent(available: true, thermalRawValue: 2) == .hot,
              "thermal serious hot")
        check(thermalAccent(available: true, thermalRawValue: 3) == .hot,
              "thermal critical hot")
        check(thermalAccent(available: false, thermalRawValue: 3)
              == .secondaryNeutral, "thermal unavailable secondary")
        check(thermalAccent(available: true, thermalRawValue: 99) == .neutral,
              "thermal unknown neutral")

        // Cmd+[: Caps Lock/Function are not inputs, so they cannot
        // reject; Shift/Option/Control do.
        check(isBackShortcut(command: true, shift: false, option: false,
                             control: false, characters: "["),
              "cmd+[ accepted")
        check(!isBackShortcut(command: true, shift: true, option: false,
                              control: false, characters: "["),
              "cmd+shift+[ rejected")
        check(!isBackShortcut(command: true, shift: false, option: true,
                              control: false, characters: "["),
              "cmd+option+[ rejected")
        check(!isBackShortcut(command: true, shift: false, option: false,
                              control: true, characters: "["),
              "cmd+control+[ rejected")
        check(!isBackShortcut(command: false, shift: false, option: false,
                              control: false, characters: "["),
              "plain [ rejected")
        check(!isBackShortcut(command: true, shift: false, option: false,
                              control: false, characters: "]"),
              "cmd+] rejected")

        // Chart placeholder/ceiling/equality.
        check(firstFiniteIndex([.nan, .nan]) == nil, "all-NaN no finite")
        check(firstFiniteIndex([.nan, 1, 2]) == 1, "leading NaN skipped")
        check(firstFiniteIndex([]) == nil, "empty no finite")
        check(historyValuesEqual([.nan, 1], [.nan, 1]), "NaN arrays equal")
        check(!historyValuesEqual([.nan], [0]), "NaN != zero")
        check(!historyValuesEqual([1], [1, 2]), "count mismatch unequal")
        check(abs(chartCeiling(values: [.nan], floor: 10) - 11.2) < 0.000001,
              "ceiling floor with headroom")
        check(abs(chartCeiling(values: [100], floor: 10) - 112) < 0.000001,
              "ceiling above peak")
        check(ceilingLabel("5.6 W") == "≤5.6 W", "ceiling label prefix")

        // Tuple conversion bounds and C-string handling.
        let doubles: (Double, Double, Double) = (1, 2, 3)
        check(tupleElements(doubles, count: 2) == [1.0, 2.0],
              "tuple prefix")
        check(tupleElements(doubles, count: 99) == [1.0, 2.0, 3.0],
              "tuple count clamped to capacity")
        let negativeCount: [Double] = tupleElements(doubles, count: -1)
        check(negativeCount.isEmpty,
              "tuple negative count empty")
        let chars: (CChar, CChar, CChar, CChar) = (104, 105, 0, 33)
        check(cString(chars) == "hi", "cString stops at NUL")
        let noNul: (CChar, CChar) = (97, 98)
        check(cString(noNul) == "ab", "cString bounded without NUL")

        // Fixed-locale formatting and AtomicFlag round-trip/concurrency.
        check(format("%.1f", 1.5) == "1.5", "format decimal point")
        let flag = AtomicFlag()
        check(flag.value == false, "atomic flag starts false")
        flag.value = true
        check(flag.value == true, "atomic flag set")
        DispatchQueue.concurrentPerform(iterations: 1000) { i in
            flag.value = i % 2 == 0
            _ = flag.value
        }
        flag.value = true
        check(flag.value == true, "atomic flag readable after contention")

        if failures > 0 {
            fatalError("\(failures) Swift pure-logic test(s) failed")
        }
        print("Swift pure-logic tests passed")
    }
}
