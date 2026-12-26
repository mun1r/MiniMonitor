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
        // Exercise the idle-sleep token lifecycle with a fake API.
        // No actual power-management assertion is made by the tests.
        var begins = 0
        var ends = 0
        let token = NSObject()
        var awake: KeepAwake? = KeepAwake(begin: {
            begins += 1
            return token
        }, end: { activity in
            check(activity === token, "Keep Awake releases the owned token")
            ends += 1
        })
        check(awake?.isEnabled == false, "Keep Awake defaults off")
        awake?.toggle()
        check(awake?.isEnabled == true && begins == 1, "Keep Awake toggle starts one activity")
        awake?.setEnabled(true)
        check(begins == 1, "Keep Awake repeated enable is idempotent")
        awake?.toggle()
        check(awake?.isEnabled == false && ends == 1, "Keep Awake toggle releases activity")
        awake?.setEnabled(false)
        check(ends == 1, "Keep Awake repeated disable is idempotent")
        awake?.setEnabled(true)
        check(begins == 2 && awake?.isEnabled == true, "Keep Awake can re-enable")
        awake = nil
        check(ends == 2, "Keep Awake deinit releases remaining activity")

        // Delayed delivery, old enable epochs, and SMART-only observations
        // must not inflate the regular alert debounce.
        var freshness = AlertFreshnessGate()
        func capture(_ t: Double, revision: UInt64 = 2) -> AlertCapture {
            AlertCapture(revision: revision, sampledAt: t, thermalRawValue: 2)
        }
        check(freshness.accept(capture(10, revision: 1), revision: 2, now: 10, regular: true) == .reject, "old alert epoch rejected")
        check(freshness.accept(capture(10), revision: 2, now: 17, regular: true) == .reject, "stale alert rejected")
        check(freshness.accept(capture(12), revision: 2, now: 11, regular: true) == .reject, "future alert rejected")
        check(freshness.accept(capture(11), revision: 2, now: 11, regular: true) == .accept, "fresh alert accepted")
        check(freshness.accept(capture(11), revision: 2, now: 12, regular: true) == .reject, "duplicate alert rejected")
        check(freshness.accept(capture(10), revision: 2, now: 12, regular: true) == .reject, "out-of-order alert rejected")
        check(freshness.accept(capture(16), revision: 2, now: 16, regular: false) == .accept, "fresh SMART-only capture accepted")
        check(freshness.accept(capture(18), revision: 2, now: 18, regular: true) == .acceptAfterGap, "SMART-only capture does not hide regular tick gap")
        freshness.reset()
        check(freshness.accept(capture(20, revision: 3), revision: 3, now: 21, regular: true) == .accept, "new epoch accepted after reset")
        check(freshness.accept(capture(.nan, revision: 3), revision: 3, now: 21, regular: true) == .reject, "invalid timestamp rejected")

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

        // Speed test bufferbloat (ms): derived from networkQuality RPM + base_rtt.
        check(speedLatencySummary(responsivenessRPM: 2000, baseRttMs: 12)
              == SpeedLatencySummary(
                    compact: "+18 ms",
                    detail: "Idle 12 ms · Loaded 30 ms (+18 ms bufferbloat · 2000 RPM)"),
              "bufferbloat delta with base_rtt")
        check(speedLatencySummary(responsivenessRPM: 6000, baseRttMs: 15)
              == SpeedLatencySummary(
                    compact: "+0 ms",
                    detail: "Idle 15 ms · Loaded 10 ms (+0 ms bufferbloat · 6000 RPM)"),
              "bufferbloat delta clamps negative jitter to zero")
        check(speedLatencySummary(responsivenessRPM: 845, baseRttMs: nil)
              == SpeedLatencySummary(
                    compact: "71 ms",
                    detail: "Loaded 71 ms (845 RPM)"),
              "loaded latency without base_rtt has no fake plus")
        check(speedLatencySummary(responsivenessRPM: nil,
                                  dlResponsivenessRPM: 1200,
                                  ulResponsivenessRPM: 600,
                                  baseRttMs: 20)
              == SpeedLatencySummary(
                    compact: "+80 ms",
                    detail: "Idle 20 ms · Loaded 100 ms (+80 ms bufferbloat · 600 RPM)"),
              "directional fallback picks worse RPM")
        check(speedLatencySummary(responsivenessRPM: 0, baseRttMs: 12) == nil,
              "zero RPM yields nil")
        check(speedLatencySummary(responsivenessRPM: .nan, baseRttMs: 12) == nil,
              "NaN RPM yields nil")

        // Popover geometry: refresh measurements never oscillate the
        // applied height.
        check(stablePopoverHeight(current: 0, measured: 400,
                                  reset: false) == 400,
              "popover height first measure")
        check(stablePopoverHeight(current: 401, measured: 400,
                                  reset: false) == 401,
              "popover height never shrinks on refresh")
        check(stablePopoverHeight(current: 400, measured: 430,
                                  reset: false) == 430,
              "popover height grows for taller content")
        check(stablePopoverHeight(current: 430, measured: 360,
                                  reset: true) == 360,
              "popover height resets on page change")

        // Number rules: overview integer/one-decimal, detail
        // one/two-decimal, watts always spaced.
        check(percentText(5.14, detail: false) == "5%",
              "overview percent integer")
        check(percentText(5.14, detail: true) == "5.1%",
              "detail percent one decimal")
        check(percentText(10.04, detail: true) == "10.0%",
              "detail CPU percent one decimal")
        check(memoryText(usedGB: 10.224, totalGB: 16, detail: false)
              == "10.2 / 16 GB", "overview memory one decimal")
        check(memoryText(usedGB: 10.224, totalGB: 16, detail: true)
              == "10.22 / 16 GB", "detail memory two decimals")
        check(memoryAmountText(16) == "16.00 GB", "physical memory")
        check(memoryAmountText(1) == "1.00 GB", "memory GB boundary")
        check(memoryAmountText(0.5) == "512.0 MB", "memory MB")
        check(memoryAmountText(1.0 / 1024) == "1.0 MB", "memory MB boundary")
        check(memoryAmountText(16.0 / (1024 * 1024)) == "16.00 KB", "memory KB")
        check(memoryAmountText(0) == "0 bytes", "memory zero")
        check(memoryAmountText(-1) == "N/A", "negative memory unavailable")
        check(memoryAmountText(.nan) == "N/A", "nonfinite memory unavailable")
        check(memoryAmountText(.infinity) == "N/A", "infinite memory unavailable")
        check(cpuCoreClusterHeader(totalCores: 10, efficiencyCores: 6, performanceCores: 4)
              == "Per-Core Usage (6E \u{00B7} 4P)", "core cluster header E/P")
        check(cpuCoreClusterHeader(totalCores: 8, efficiencyCores: 0, performanceCores: 0)
              == "Per-Core Usage (8 cores)", "core cluster header fallback")
        check(cpuCoreClusterHeader(totalCores: 0, efficiencyCores: 0, performanceCores: 0)
              == "Per-Core Usage", "core cluster header empty")
        check(compactStorageSizeText(144) == "144 GB", "compact storage GB")
        check(compactStorageSizeText(1000) == "1.0 TB", "compact storage TB")
        check(compactStorageSizeText(2048) == "2.0 TB", "compact storage 2 TB")
        check(wattsText(3.24) == "3.2 W", "watts spaced")
        check(powerHistoryVisibleLabel("History \u{00B7} System \u{00B7} ~5\u{2013}6 min")
              == "History \u{00B7} System",
              "history visible label drops span")
        check(powerHistoryVisibleLabel("History \u{00B7} SoC package \u{00B7} ~5\u{2013}6 min")
              == "History \u{00B7} SoC package",
              "history visible label SoC package drops span")
        check(powerHistoryVisibleLabel("History \u{00B7} unavailable")
              == "History \u{00B7} unavailable",
              "history visible label unavailable")

        // Thermal accent: unavailable overrides critical; unknown neutral.
        check(thermalAccent(available: true, thermalRawValue: 0) == .neutral,
              "thermal nominal neutral")
        check(thermalAccent(available: true, thermalRawValue: 1) == .warn,
              "thermal fair warn")
        check(thermalAccent(available: true, thermalRawValue: 2) == .serious,
              "thermal serious")
        check(thermalAccent(available: true, thermalRawValue: 3) == .hot,
              "thermal critical hot")
        check(thermalAccent(available: false, thermalRawValue: 3)
              == .secondaryNeutral, "thermal unavailable secondary")
        check(thermalAccent(available: true, thermalRawValue: 99) == .neutral,
              "thermal unknown neutral")

        // Apple silicon thermal state descriptions.
        check(thermalStateDescription(0).contains("normal limits"),
              "thermal nominal description")
        check(thermalStateDescription(1).contains("elevated"),
              "thermal fair description")
        check(thermalStateDescription(2).contains("Performance may be reduced"),
              "thermal serious description")
        check(thermalStateDescription(3).contains("Performance may be significantly affected"),
              "thermal critical description")
        check(thermalStateDescription(99).contains("unavailable"),
              "thermal unknown description")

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

        // Chart ceiling/equality.
        check(historyValuesEqual([.nan, 1], [.nan, 1]), "NaN arrays equal")
        check(!historyValuesEqual([.nan], [0]), "NaN != zero")
        check(!historyValuesEqual([1], [1, 2]), "count mismatch unequal")
        check(abs(chartCeiling(values: [.nan], floor: 10) - 11.2) < 0.000001,
              "ceiling floor with headroom")
        check(abs(chartCeiling(values: [100], floor: 10) - 112) < 0.000001,
              "ceiling above peak")
        check(ceilingLabel("5.6 W") == "≤5.6 W", "ceiling label prefix")
        check(abs(chartCeiling(primary: [10, .nan], secondary: [50],
                               floor: 10) - 56) < 0.000001,
              "dual ceiling spans both series")
        check(abs(chartCeiling(primary: [], secondary: [.nan],
                               floor: 10) - 11.2) < 0.000001,
              "dual ceiling floor when no finite points")

        // One-pass chart layout: segment splitting and coordinates
        // must match the previous nested-segment construction.
        let emptyPlot = chartPlot(values: [], maxValue: 100,
                                  plotRight: 59, step: 1, padBottom: 3,
                                  usableHeight: 40)
        check(emptyPlot.points.isEmpty && emptyPlot.segmentStarts.isEmpty,
              "chart plot empty")
        let gapPlot = chartPlot(values: [.nan, .infinity],
                                maxValue: 100, plotRight: 59, step: 1,
                                padBottom: 3, usableHeight: 40)
        check(gapPlot.points.isEmpty && gapPlot.segmentStarts.isEmpty,
              "chart plot all non-finite has no segments")
        let singlePlot = chartPlot(values: [50], maxValue: 100,
                                   plotRight: 59, step: 1, padBottom: 3,
                                   usableHeight: 40)
        check(singlePlot.points == [ChartPlotPoint(index: 0, x: 59, y: 23)]
              && singlePlot.segmentStarts == [0],
              "chart plot single point on live edge")
        // [0, 100, NaN, 50, 25]: two segments, original indices
        // kept, right-aligned x, y normalized and clamped.
        let splitPlot = chartPlot(values: [0, 100, .nan, 50, 25],
                                  maxValue: 100, plotRight: 59, step: 10,
                                  padBottom: 3, usableHeight: 40)
        check(splitPlot.segmentStarts == [0, 2],
              "chart plot NaN splits segments")
        check(splitPlot.points.map { $0.index } == [0, 1, 3, 4],
              "chart plot keeps sample indices")
        check(splitPlot.points.map { $0.x } == [19, 29, 49, 59],
              "chart plot right-aligned x")
        check(splitPlot.points.map { $0.y } == [3, 43, 23, 13],
              "chart plot normalized y")
        check(splitPlot.segmentEnd(0) == 2 && splitPlot.segmentEnd(1) == 4,
              "chart plot segment ends")
        let clampedPlot = chartPlot(values: [-10, 250], maxValue: 100,
                                    plotRight: 59, step: 10, padBottom: 3,
                                    usableHeight: 40)
        check(clampedPlot.points.map { $0.y } == [3, 43],
              "chart plot clamps out-of-range values")
        let leadingGap = chartPlot(values: [.nan, 10, 20], maxValue: 100,
                                   plotRight: 59, step: 10, padBottom: 3,
                                   usableHeight: 40)
        check(leadingGap.segmentStarts == [0]
              && leadingGap.points.map { $0.index } == [1, 2],
              "chart plot leading gap starts one segment")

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

        // One-line overview Thermal & Power text: thermal state label
        // paired with watts when available or "-- W" when unavailable.
        check(overviewThermalPowerText(thermalLabel: "Nominal",
                                       powerAvailable: true,
                                       powerLabel: "System",
                                       wattsText: "4.9 W") == "Nominal · System 4.9 W",
              "overview thermal power nominal available")
        check(overviewThermalPowerText(thermalLabel: "Serious",
                                       powerAvailable: true,
                                       powerLabel: "SoC",
                                       wattsText: "11.2 W") == "Serious · SoC 11.2 W",
              "overview thermal power serious available")
        check(overviewThermalPowerText(thermalLabel: "Critical",
                                       powerAvailable: true,
                                       powerLabel: "System",
                                       wattsText: "18.5 W") == "Critical · System 18.5 W",
              "overview thermal power critical available")
        check(overviewThermalPowerText(thermalLabel: "Nominal",
                                       powerAvailable: false,
                                       powerLabel: "",
                                       wattsText: "0.0 W") == "Nominal · -- W",
              "overview thermal power nominal unavailable")
        check(overviewThermalPowerText(thermalLabel: "Serious",
                                       powerAvailable: false,
                                       powerLabel: "",
                                       wattsText: "0.0 W") == "Serious · -- W",
              "overview thermal power serious unavailable")
        check(overviewThermalPowerText(thermalLabel: "Critical",
                                       powerAvailable: false,
                                       powerLabel: "",
                                       wattsText: "0.0 W") == "Critical · -- W",
              "overview thermal power critical unavailable")

        // Icon-only width: symbol width + 2 pt padding per side,
        // 26 pt fallback when the symbol width is unknown.
        check(iconOnlyMenuBarWidth(symbolWidth: 17.2) == 22,
              "icon width symbol plus padding")
        check(iconOnlyMenuBarWidth(symbolWidth: 18) == 22,
              "icon width exact symbol")
        check(iconOnlyMenuBarWidth(symbolWidth: 24.1) == 29,
              "icon width wider symbol widens slot")
        check(iconOnlyMenuBarWidth(symbolWidth: nil) == 26,
              "icon width unknown fallback")
        check(iconOnlyMenuBarWidth(symbolWidth: 0) == 26,
              "icon width zero fallback")
        check(iconOnlyMenuBarWidth(symbolWidth: .nan) == 26,
              "icon width NaN fallback")

        // Thermal icon level mapping from ProcessInfo.ThermalState raw values.
        check(thermalIconLevel(rawValue: 0) == .nominal,
              "thermal icon level nominal")
        check(thermalIconLevel(rawValue: 1) == .fair,
              "thermal icon level moderate")
        check(thermalIconLevel(rawValue: 2) == .serious,
              "thermal icon level heavy")
        check(thermalIconLevel(rawValue: 3) == .critical,
              "thermal icon level critical")
        check(thermalIconLevel(rawValue: -1) == .unknown,
              "thermal icon level negative unknown")
        check(thermalIconLevel(rawValue: 99) == .unknown,
              "thermal icon level out-of-range unknown")

        // Default icon remains a waveform in every state, and the color-
        // independent version identifies each state with a different shape.
        let thermalStates = [0, 1, 2, 3, 99]
        for rawValue in thermalStates {
            check(thermalIconSymbolName(rawValue: rawValue, differentiateWithoutColor: false)
                  == "waveform.path.ecg", "standard mode retains waveform")
        }
        check(Set(thermalStates.map {
            thermalIconSymbolName(rawValue: $0, differentiateWithoutColor: true)
        }).count == thermalStates.count, "color-independent thermal silhouettes are distinct")

        // Conditional thermal indicator: monochrome template only when Nominal.
        check(menuBarThermalIconIsTemplate(rawValue: 0),
              "nominal thermal icon uses monochrome template")
        for nonNominal in [1, 2, 3, -1, 99] {
            check(!menuBarThermalIconIsTemplate(rawValue: nonNominal),
                  "non-nominal thermal icon (\(nonNominal)) is not template")
        }

        // E/P core cluster layout: E-cores first, P-cores second, nil on mismatch/single cluster.
        let m4Layout = cpuCoreClusterLayout(
            clusters: [.performance, .efficiency, .performance, .efficiency,
                       .efficiency, .efficiency, .efficiency, .efficiency,
                       .performance, .performance],
            totalCores: 10)
        check(m4Layout == CPUCoreClusterLayout(
                orderedIndices: [1, 3, 4, 5, 6, 7, 0, 2, 8, 9],
                efficiencyCount: 6,
                performanceCount: 4),
              "M4 cluster layout groups E then P ascending")
        check(cpuCoreClusterLayout(clusters: [.efficiency, .efficiency], totalCores: 2) == nil,
              "single cluster returns nil")
        check(cpuCoreClusterLayout(clusters: [.efficiency, .performance], totalCores: 4) == nil,
              "cluster count mismatch returns nil")
        check(cpuCoreClusterLayout(clusters: [], totalCores: 0) == nil,
              "empty cluster layout returns nil")

        // Memory process group title formatting.
        check(memoryProcessGroupTitle(name: "Microsoft Edge", processCount: 10)
              == "Microsoft Edge (10)", "multi-process memory group title")
        check(memoryProcessGroupTitle(name: "WindowServer", processCount: 1)
              == "WindowServer", "single-process memory group title")
        check(memoryProcessGroupTitle(name: "Finder", processCount: 0)
              == "Finder", "zero-count memory group title omits suffix")

        let pageSelection = AtomicFlag()
        let initialFlag = pageSelection.state
        pageSelection.value = true
        check(pageSelection.state.visible && pageSelection.state.revision != initialFlag.revision, "page entry advances revision")
        let enteredRevision = pageSelection.state.revision
        pageSelection.value = true
        check(pageSelection.state.revision == enteredRevision, "same selection is idempotent")
        pageSelection.value = false
        pageSelection.value = true
        check(pageSelection.state.revision != enteredRevision, "rapid page re-entry invalidates old samples")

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

        // Opt-in alerts engine: sustained counts, hysteresis,
        // cooldowns, escalation, silent baselines, network debounce.
        func alertSample(thermal: Int = 0,
                         memoryPressure: Int = 1,
                         memoryPercent: Double? = nil,
                         diskPercent: Double? = nil,
                         diskFreeGB: Double? = nil,
                         smart: AlertSmartState? = nil,
                         network: AlertNetworkState? = nil,
                         networkLookupFailed: Bool = false,
                         diskLookupFailed: Bool = false)
            -> AlertSample {
            AlertSample(thermalRawValue: thermal,
                        memoryPressureRawValue: memoryPressure,
                        memoryPercent: memoryPercent,
                        diskUsedPercent: diskPercent,
                        diskFreeGB: diskFreeGB,
                        smart: smart,
                        network: network,
                        networkLookupFailed: networkLookupFailed,
                        diskLookupFailed: diskLookupFailed)
        }

        var thermalEngine = AlertEngine()
        check(thermalEngine.evaluate(alertSample(thermal: 2), now: 0)
              .isEmpty, "thermal serious sample 1 silent")
        check(thermalEngine.evaluate(alertSample(thermal: 2), now: 2)
              .isEmpty, "thermal serious sample 2 silent")
        let thermalEvents = thermalEngine.evaluate(
            alertSample(thermal: 2), now: 4)
        check(thermalEvents.count == 1
              && thermalEvents.first?.category == .thermal
              && thermalEvents.first?.severity == 1
              && thermalEvents.first?.message
                    == "Thermal state is Serious. The Mac is running hot.",
              "thermal serious fires on sample 3")
        check(thermalEngine.evaluate(alertSample(thermal: 2), now: 6)
              .isEmpty, "thermal serious does not repeat in episode")
        // Escalation bypasses the 30-minute cooldown, but still
        // needs its own consecutive samples.
        check(thermalEngine.evaluate(alertSample(thermal: 3), now: 8)
              .isEmpty, "thermal critical sample 1 silent")
        _ = thermalEngine.evaluate(alertSample(thermal: 3), now: 10)
        let criticalEvents = thermalEngine.evaluate(
            alertSample(thermal: 3), now: 12)
        check(criticalEvents.count == 1
              && criticalEvents.first?.severity == 2
              && criticalEvents.first?.message
                    == "Thermal state is Critical. The Mac is running hot.",
              "thermal critical escalates through cooldown")
        // Re-arm on nominal, then heavy again inside the cooldown
        // is suppressed; it fires once the cooldown has elapsed and
        // the condition is still sustained.
        _ = thermalEngine.evaluate(alertSample(thermal: 0), now: 14)
        _ = thermalEngine.evaluate(alertSample(thermal: 2), now: 16)
        _ = thermalEngine.evaluate(alertSample(thermal: 2), now: 18)
        check(thermalEngine.evaluate(alertSample(thermal: 2), now: 20)
              .isEmpty, "thermal repeat suppressed by cooldown")
        check(thermalEngine.evaluate(alertSample(thermal: 2),
                                     now: 12 + 1800).count == 1,
              "thermal refires after cooldown while sustained")
        // Unknown reading resets the consecutive run.
        var unknownEngine = AlertEngine()
        _ = unknownEngine.evaluate(alertSample(thermal: 2), now: 0)
        _ = unknownEngine.evaluate(alertSample(thermal: 2), now: 2)
        _ = unknownEngine.evaluate(alertSample(thermal: -1), now: 4)
        check(unknownEngine.evaluate(alertSample(thermal: 2), now: 6)
              .isEmpty, "thermal unknown resets consecutive run")

        var memoryEngine = AlertEngine()
        var memoryFired = false
        for i in 0..<14 {
            memoryFired = memoryFired || !memoryEngine.evaluate(
                alertSample(memoryPressure: 2, memoryPercent: 92),
                now: Double(i * 2)).isEmpty
        }
        check(!memoryFired, "memory warning silent before 15 samples")
        let memoryEvents = memoryEngine.evaluate(
            alertSample(memoryPressure: 2, memoryPercent: 92), now: 28)
        check(memoryEvents.count == 1
              && memoryEvents.first?.category == .memoryPressure
              && memoryEvents.first?.message.contains("92%") == true,
              "memory warning fires on sample 15 with percent")

        var diskEngine = AlertEngine()
        _ = diskEngine.evaluate(alertSample(diskPercent: 91,
                                            diskFreeGB: 22.5), now: 0)
        _ = diskEngine.evaluate(alertSample(diskPercent: 91,
                                            diskFreeGB: 22.5), now: 30)
        let diskEvents = diskEngine.evaluate(
            alertSample(diskPercent: 91, diskFreeGB: 22.5), now: 60)
        check(diskEvents.count == 1
              && diskEvents.first?.category == .diskFull
              && diskEvents.first?.message == "Startup disk is 91% full. 22.5 GB available.",
              "disk fires at 91 percent after 3 fresh samples")
        // Hysteresis: 87% is inside the band, so returning to 91%
        // after the cooldown still does not refire...
        let afterCooldown = 60.0 + 43200.0
        _ = diskEngine.evaluate(alertSample(diskPercent: 87), now: afterCooldown)
        var diskRefired = false
        for i in 0..<3 {
            diskRefired = diskRefired || !diskEngine.evaluate(
                alertSample(diskPercent: 91),
                now: afterCooldown + Double(i * 30)).isEmpty
        }
        check(!diskRefired, "disk hysteresis band does not re-arm")
        // ...but dropping below 85% re-arms.
        _ = diskEngine.evaluate(alertSample(diskPercent: 84),
                                now: afterCooldown + 120)
        _ = diskEngine.evaluate(alertSample(diskPercent: 91),
                                now: afterCooldown + 150)
        _ = diskEngine.evaluate(alertSample(diskPercent: 91),
                                now: afterCooldown + 180)
        check(diskEngine.evaluate(alertSample(diskPercent: 91),
                                  now: afterCooldown + 210).count == 1,
              "disk refires after re-arm below 85 percent")
        // Stale ticks (nil percent) neither advance nor reset.
        var staleDiskEngine = AlertEngine()
        _ = staleDiskEngine.evaluate(alertSample(diskPercent: 95), now: 0)
        _ = staleDiskEngine.evaluate(alertSample(), now: 2)
        _ = staleDiskEngine.evaluate(alertSample(diskPercent: 95), now: 30)
        check(staleDiskEngine.evaluate(alertSample(diskPercent: 95),
                                       now: 60).count == 1,
              "disk stale tick does not reset consecutive run")

        // A failed actual volume read is not a skipped status tick.
        var failedDiskEngine = AlertEngine()
        _ = failedDiskEngine.evaluate(alertSample(diskPercent: 95), now: 0)
        _ = failedDiskEngine.evaluate(alertSample(diskPercent: 95), now: 30)
        _ = failedDiskEngine.evaluate(alertSample(diskLookupFailed: true), now: 60)
        check(failedDiskEngine.evaluate(alertSample(diskPercent: 95), now: 90).isEmpty,
              "failed capacity read resets sustained run")
        check(failedDiskEngine.evaluate(alertSample(diskPercent: 95), now: 120).isEmpty,
              "capacity must have three fresh successes after failure")
        check(failedDiskEngine.evaluate(alertSample(diskPercent: 95), now: 150).count == 1,
              "disk alerts after three new successes")

        var smartEngine = AlertEngine()
        let smartOK = AlertSmartState(statusOK: true, mediaErrors: 0)
        let smartBad = AlertSmartState(statusOK: false, mediaErrors: 0)
        check(smartEngine.evaluate(alertSample(smart: smartBad), now: 0)
              .isEmpty, "smart first sample is silent baseline")
        _ = smartEngine.evaluate(alertSample(smart: smartOK), now: 300)
        let smartEvents = smartEngine.evaluate(
            alertSample(smart: smartBad), now: 600)
        check(smartEvents.count == 1
              && smartEvents.first?.category == .smart
              && smartEvents.first?.message == "Internal SSD SMART status is no longer Verified.",
              "smart Verified to not-Verified fires")
        let smartErrors = AlertSmartState(statusOK: false,
                                          mediaErrors: 2)
        check(smartEngine.evaluate(alertSample(smart: smartErrors),
                                   now: 900).isEmpty,
              "smart worsening suppressed by cooldown")
        let smartMoreErrors = AlertSmartState(statusOK: false,
                                              mediaErrors: 3)
        check(smartEngine.evaluate(alertSample(smart: smartMoreErrors),
                                   now: 600 + 86400).count == 1,
              "smart media-error increase fires after cooldown")

        var networkEngine = AlertEngine()
        let netBoth = AlertNetworkState(ethConnected: true,
                                        ethIPv4: "192.168.0.10",
                                        wifiConnected: true,
                                        wifiIPv4: "192.168.0.11")
        let netWifiOnly = AlertNetworkState(ethConnected: false,
                                            ethIPv4: "",
                                            wifiConnected: true,
                                            wifiIPv4: "192.168.0.11")
        check(networkEngine.evaluate(alertSample(network: netBoth),
                                     now: 0).isEmpty,
              "network first sample is silent baseline")
        _ = networkEngine.evaluate(alertSample(network: netWifiOnly),
                                   now: 30)
        _ = networkEngine.evaluate(alertSample(network: netWifiOnly),
                                   now: 60)
        check(networkEngine.evaluate(alertSample(network: netBoth),
                                     now: 90).isEmpty,
              "network flap back to baseline does not fire")
        _ = networkEngine.evaluate(alertSample(network: netWifiOnly),
                                   now: 120)
        // Sleep/wake boundary clears the pending debounce count.
        networkEngine.noteSleepWakeBoundary()
        _ = networkEngine.evaluate(alertSample(network: netWifiOnly),
                                   now: 150)
        check(networkEngine.evaluate(alertSample(network: netWifiOnly),
                                     now: 180).isEmpty,
              "network debounce restarts after sleep boundary")
        let networkEvents = networkEngine.evaluate(
            alertSample(network: netWifiOnly), now: 210)
        check(networkEvents.count == 1
              && networkEvents.first?.category == .network
              && networkEvents.first?.message
                    .contains("Ethernet disconnected") == true,
              "network stable change fires with description")
        check(networkEngine.evaluate(alertSample(network: netWifiOnly),
                                     now: 240).isEmpty,
              "network new baseline does not repeat")

        // Real background cadence: 14 light ticks between each
        // IP lookup. Reused or skipped samples cannot advance stability,
        // but also must not erase the pending change.
        var backgroundNetwork = AlertEngine()
        _ = backgroundNetwork.evaluate(alertSample(network: netBoth), now: 0)
        for i in 1...44 {
            let observed = i % 15 == 0 ? netWifiOnly : nil
            check(backgroundNetwork.evaluate(alertSample(network: observed),
                                             now: Double(i * 2)).isEmpty,
                  "background network change silent until third fresh lookup")
        }
        check(backgroundNetwork.evaluate(alertSample(network: netWifiOnly),
                                         now: 90).count == 1,
              "background network debounce survives skipped light ticks")

        var failedNetwork = AlertEngine()
        _ = failedNetwork.evaluate(alertSample(network: netBoth), now: 0)
        _ = failedNetwork.evaluate(alertSample(network: netWifiOnly), now: 30)
        _ = failedNetwork.evaluate(alertSample(network: netWifiOnly), now: 60)
        _ = failedNetwork.evaluate(alertSample(networkLookupFailed: true), now: 90)
        check(failedNetwork.evaluate(alertSample(network: netWifiOnly), now: 120).isEmpty,
              "failed network lookup resets debounce")
        check(failedNetwork.evaluate(alertSample(network: netWifiOnly), now: 150).isEmpty,
              "two new successful network observations remain silent")
        check(failedNetwork.evaluate(alertSample(network: netWifiOnly), now: 180).count == 1,
              "third new successful network observation alerts")

        if failures > 0 {
            fatalError("\(failures) Swift pure-logic test(s) failed")
        }
        print("Swift pure-logic tests passed")
    }
}
