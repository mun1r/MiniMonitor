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

        // One-line overview Network text: normal is rates only;
        // abnormal states stay visible concisely.
        func netText(counters: Bool = true, rate: Bool = true,
                     reason: Int32 = 0, lookup: Bool = true,
                     ipv4: Bool = true, connection: Bool = true,
                     wifiOn: Bool = true) -> String {
            overviewNetworkText(countersAvailable: counters,
                                rateAvailable: rate,
                                rateReasonRawValue: reason,
                                rateText: "↓ 512 B/s · ↑ 512 B/s",
                                addressLookupAvailable: lookup,
                                hasIPv4: ipv4,
                                hasConnection: connection,
                                wifiPowerOn: wifiOn)
        }
        check(netText() == "↓ 512 B/s · ↑ 512 B/s",
              "overview network normal rates only")
        check(netText(counters: false, rate: false, reason: 6)
              == "N/A · counter scan failed",
              "overview network counters unavailable")
        check(netText(counters: false, rate: false, reason: 6,
                      lookup: false, ipv4: false)
              == "N/A · scan/address failed",
              "overview network scan and address failed")
        check(netText(counters: false, rate: false, reason: 1,
                      lookup: false, ipv4: false)
              == "N/A · new baseline",
              "overview network baseline claims no failure")
        check(netText(rate: false, reason: 2)
              == "Rate N/A · interfaces changed",
              "overview network rate reason")
        check(netText(rate: false, reason: 5, lookup: false,
                      ipv4: false)
              == "Rate N/A · address failed",
              "overview network rate plus address issue")
        check(netText(lookup: false, ipv4: false)
              == "Address lookup failed",
              "overview network address lookup failed")
        check(netText(ipv4: false) == "No IPv4 address",
              "overview network no IPv4")
        check(netText(ipv4: false, connection: false)
              == "No IPv4 address",
              "overview network no IPv4 precedence")
        check(netText(connection: false) == "No Ethernet or Wi-Fi",
              "overview network no connection")
        check(netText(connection: false, wifiOn: false)
              == "Wi-Fi off · no Ethernet",
              "overview network Wi-Fi off")

        // One-line overview Power text: nominal hides Normal text;
        // non-nominal thermal stays visible, unavailable is honest.
        check(overviewPowerText(available: true, sourceLabel: "System",
                                wattsText: "4.9W", thermalRawValue: 0,
                                thermalLabel: "Normal") == "System 4.9W",
              "overview power nominal")
        check(overviewPowerText(available: true, sourceLabel: "SoC",
                                wattsText: "1.6W", thermalRawValue: 1,
                                thermalLabel: "Fair") == "SoC 1.6W · Fair",
              "overview power fair visible")
        check(overviewPowerText(available: true, sourceLabel: "System",
                                wattsText: "9.0W", thermalRawValue: 3,
                                thermalLabel: "Critical")
              == "System 9.0W · Critical",
              "overview power critical visible")
        check(overviewPowerText(available: false, sourceLabel: "Power",
                                wattsText: "--W", thermalRawValue: 0,
                                thermalLabel: "Normal") == "--W",
              "overview power unavailable")
        check(overviewPowerText(available: false, sourceLabel: "Power",
                                wattsText: "--W", thermalRawValue: 2,
                                thermalLabel: "Serious")
              == "--W · Serious",
              "overview power unavailable serious visible")

        // Overview System value columns: primary/secondary split is
        // digit-count independent and carries no padding spaces;
        // accessibility text stays natural.
        check(overviewPercentValue(available: true, percent: 6,
                                   tempC: 51)
              == OverviewValueParts(primary: "6%", secondary: "· 51°C",
                                    accessibility: "6% · 51°C"),
              "overview cpu single digit")
        check(overviewPercentValue(available: true, percent: 23,
                                   tempC: 44)
              == OverviewValueParts(primary: "23%", secondary: "· 44°C",
                                    accessibility: "23% · 44°C"),
              "overview gpu double digit")
        check(overviewPercentValue(available: true, percent: 100,
                                   tempC: 125).primary == "100%",
              "overview percent hundred fits primary")
        check(overviewPercentValue(available: true, percent: 100,
                                   tempC: 125).secondary == "· 125°C",
              "overview temp three digits secondary")
        check(overviewPercentValue(available: true, percent: 140,
                                   tempC: nil).primary == "100%",
              "overview percent clamped to column")
        check(overviewPercentValue(available: true, percent: 6,
                                   tempC: nil)
              == OverviewValueParts(primary: "6%", secondary: "",
                                    accessibility: "6%"),
              "overview percent missing temp")
        check(overviewPercentValue(available: true, percent: 6,
                                   tempC: .nan).secondary == "",
              "overview percent non-finite temp omitted")
        check(overviewPercentValue(available: false, percent: 6,
                                   tempC: 51)
              == OverviewValueParts(primary: "N/A", secondary: "",
                                    accessibility: "N/A"),
              "overview percent unavailable")
        check(overviewMemoryValue(available: true, usedGB: 7.3,
                                  totalGB: 16)
              == OverviewValueParts(primary: "7.3",
                                    secondary: "/ 16 GB",
                                    accessibility: "7.3 / 16 GB"),
              "overview memory single digit")
        check(overviewMemoryValue(available: true, usedGB: 16.0,
                                  totalGB: 16).primary == "16.0",
              "overview memory full fits primary")
        check(overviewMemoryValue(available: true, usedGB: 11.04,
                                  totalGB: 16).primary == "11.0",
              "overview memory one decimal")
        check(overviewMemoryValue(available: false, usedGB: 7.3,
                                  totalGB: 16)
              == OverviewValueParts(primary: "N/A", secondary: "",
                                    accessibility: "N/A"),
              "overview memory unavailable")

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
