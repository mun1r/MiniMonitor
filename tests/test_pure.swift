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
              "detail GPU percent one decimal")
        check(memoryText(usedGB: 10.224, totalGB: 16, detail: false)
              == "10.2 / 16 GB", "overview memory one decimal")
        check(memoryText(usedGB: 10.224, totalGB: 16, detail: true)
              == "10.22 / 16 GB", "detail memory two decimals")
        check(wattsText(3.24) == "3.2 W", "watts spaced")
        // Other SoC: package remainder, tolerance-clamped, never
        // invented when components exceed the package implausibly.
        check(socOtherPowerW(packageW: 0.48, cpuW: 0.18, gpuW: 0.06,
                             aneW: 0, dramW: 0.06)
              .map { abs($0 - 0.18) < 0.0001 } == true,
              "other SoC remainder")
        check(socOtherPowerW(packageW: 0.30, cpuW: 0.18, gpuW: 0.06,
                             aneW: 0, dramW: 0.08) == 0,
              "other SoC tolerance clamps to zero")
        check(socOtherPowerW(packageW: 0.20, cpuW: 0.18, gpuW: 0.06,
                             aneW: 0, dramW: 0.06) == nil,
              "other SoC implausible nil")
        check(socOtherPowerW(packageW: .nan, cpuW: 0.18, gpuW: 0.06,
                             aneW: 0, dramW: 0.06) == nil,
              "other SoC NaN nil")
        check(powerHistoryVisibleLabel("History \u{00B7} System \u{00B7} ~5\u{2013}6 min")
              == "History \u{00B7} System",
              "history visible label drops span")
        check(powerHistoryVisibleLabel("History \u{00B7} unavailable")
              == "History \u{00B7} unavailable",
              "history visible label unavailable")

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

        // Thermal middle-column text: short visible form fits the
        // popover; spoken form spells out averaging window/source.
        // Fallback/unavailable reasons visible, never tooltip-only.
        check(hotspotThermalDetail(
                available: true, sourceRawValue: 1, validCount: 14,
                expectedCount: 14, averageSeconds: 10,
                representativeAvailable: true,
                representativeCelsius: 41.4, rawCelsius: 56.2,
                fallbackText: "TCMz fallback",
                lastText: "middle-tier median")
              == ThermalDetailText(
                    visible: "med 41° · now 56°",
                    spoken: "10-second trailing average, "
                        + "representative median 41°, "
                        + "current raw maximum 56°"),
              "thermal P detail")
        check(hotspotThermalDetail(
                available: true, sourceRawValue: 1, validCount: 9,
                expectedCount: 9, averageSeconds: 5,
                representativeAvailable: false,
                representativeCelsius: 0, rawCelsius: 47,
                fallbackText: "representative median",
                lastText: "representative median")
              == ThermalDetailText(
                    visible: "med -- · now 47°",
                    spoken: "5-second trailing average, "
                        + "representative median unavailable, "
                        + "current raw maximum 47°"),
              "thermal GPU detail median unavailable")
        check(hotspotThermalDetail(
                available: true, sourceRawValue: 2, validCount: 1,
                expectedCount: 1, averageSeconds: 10,
                representativeAvailable: true,
                representativeCelsius: 41, rawCelsius: 52,
                fallbackText: "TCMz fallback",
                lastText: "middle-tier median")
              == ThermalDetailText(
                    visible: "TCMz fallback",
                    spoken: "10-second trailing average, TCMz fallback"),
              "thermal hotspot fallback detail")
        check(hotspotThermalDetail(
                available: false, sourceRawValue: 0, validCount: 2,
                expectedCount: 6, averageSeconds: 5,
                representativeAvailable: false,
                representativeCelsius: 0, rawCelsius: 0,
                fallbackText: "middle-tier median",
                lastText: "representative median")
              == ThermalDetailText(
                    visible: "Insufficient data",
                    spoken: "unavailable; insufficient sensor data (2 of 6 sensors)"),
              "thermal hotspot unavailable detail")
        check(socThermalDetail(
                available: true, sourceRawValue: 1, validCount: 14,
                expectedCount: 14, pmu2Available: true,
                pmu2SourceRawValue: 1, pmu2Celsius: 36.4)
              == ThermalDetailText(visible: "PMU2 36°",
                                   spoken: "PMU2 36°"),
              "thermal SoC detail")
        check(socThermalDetail(
                available: true, sourceRawValue: 2, validCount: 17,
                expectedCount: 17, pmu2Available: true,
                pmu2SourceRawValue: 2, pmu2Celsius: 36)
              == ThermalDetailText(
                    visible: "TPD fallback · PMU2 36°",
                    spoken: "SMC TPD median fallback, PMU2 36°, "
                        + "SMC TRD median fallback"),
              "thermal SoC fallback detail")
        check(socThermalDetail(
                available: false, sourceRawValue: 0, validCount: 0,
                expectedCount: 14, pmu2Available: false,
                pmu2SourceRawValue: 0, pmu2Celsius: 0)
              == ThermalDetailText(
                    visible: "Insufficient data",
                    spoken: "unavailable; insufficient sensor data (0 of 14 sensors)"),
              "thermal SoC unavailable detail")
        check(ssdThermalDetail(available: true, sourceRawValue: 1,
                               validCount: 5, expectedCount: 5)
              == ThermalDetailText(
                    visible: "NAND + TH",
                    spoken: "median of NAND and SMC TH sensors"),
              "thermal SSD detail")
        check(ssdThermalDetail(available: true, sourceRawValue: 2,
                               validCount: 1, expectedCount: 1)
              == ThermalDetailText(visible: "TH0p fallback",
                                   spoken: "TH0p fallback"),
              "thermal SSD fallback detail")
        check(ssdThermalDetail(available: true, sourceRawValue: 3,
                               validCount: 1, expectedCount: 1)
              == ThermalDetailText(visible: "NAND only fallback",
                                   spoken: "NAND only fallback"),
              "thermal SSD last detail")
        check(ssdThermalDetail(available: false, sourceRawValue: 0,
                               validCount: 1, expectedCount: 5)
              == ThermalDetailText(
                    visible: "Insufficient data",
                    spoken: "unavailable; insufficient sensor data (1 of 5 sensors)"),
              "thermal SSD unavailable detail")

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
                                thermalLabel: "Normal") == "-- W",
              "overview power unavailable")
        check(overviewPowerText(available: false, sourceLabel: "Power",
                                wattsText: "--W", thermalRawValue: 2,
                                thermalLabel: "Serious")
              == "-- W · Serious",
              "overview power unavailable serious visible")

        // Detailed menu-bar compact rates: 1024-based bands mirroring
        // mm_format_rate, rounding-aware promotion, honest "--".
        check(compactMenuBarRate(0) == "0B", "menu rate zero")
        check(compactMenuBarRate(542) == "542B", "menu rate bytes")
        check(compactMenuBarRate(1023.4) == "1023B", "menu rate max bytes")
        check(compactMenuBarRate(1023.5) == "1K", "menu rate promotes to K")
        check(compactMenuBarRate(340 * 1024) == "340K", "menu rate K")
        check(compactMenuBarRate(1_048_576 * 0.95 - 1) == "973K",
              "menu rate max K")
        check(compactMenuBarRate(1_048_576) == "1.0M", "menu rate M")
        check(compactMenuBarRate(45.2 * 1_048_576) == "45.2M",
              "menu rate M decimal")
        check(compactMenuBarRate(1_073_741_824 * 0.95 - 1) == "972.8M",
              "menu rate max M")
        check(compactMenuBarRate(1_073_741_824) == "1.0G", "menu rate G")
        check(compactMenuBarRate(1.5 * 1_073_741_824) == "1.5G",
              "menu rate G decimal")
        check(compactMenuBarRate(-1) == "--", "menu rate negative")
        check(compactMenuBarRate(.nan) == "--", "menu rate NaN")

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

        // Detailed 2-line menu bar values: honest "--" when unavailable.
        check(detailedMenuBarValues(
                cpuAvailable: true, cpuUsage: 6.4,
                gpuAvailable: true, gpuUsage: 10.2,
                memoryAvailable: true, memoryPercent: 64.1,
                powerAvailable: true, powerSourceLabel: "System",
                powerWatts: 3.54,
                networkRateAvailable: true, netInBps: 1_258_291, netOutBps: 348_160,
                diskIORateAvailable: true, diskReadBps: 12_288, diskWriteBps: 18_432)
              == DetailedMenuBarValues(
                    cpu: "6%", gpu: "10%", ram: "64%",
                    powerLabel: "SYS", power: "3.5W",
                    netDown: "1.2M", netUp: "340K",
                    diskRead: "12K", diskWrite: "18K"),
              "detailed menu bar all available")
        check(detailedMenuBarValues(
                cpuAvailable: false, cpuUsage: 0,
                gpuAvailable: false, gpuUsage: 0,
                memoryAvailable: false, memoryPercent: 0,
                powerAvailable: false, powerSourceLabel: "Power",
                powerWatts: 0,
                networkRateAvailable: false, netInBps: 0, netOutBps: 0,
                diskIORateAvailable: false, diskReadBps: 0, diskWriteBps: 0)
              == DetailedMenuBarValues(
                    cpu: "--", gpu: "--", ram: "--",
                    powerLabel: "PWR", power: "--",
                    netDown: "--", netUp: "--",
                    diskRead: "--", diskWrite: "--"),
              "detailed menu bar unavailable stays dashes")
        // Extreme values still format to the widest strings the
        // fixed columns were sized for; mixed availability keeps
        // each column honest independently, and the power label
        // follows the source (SYS/SOC, PWR when unavailable).
        check(detailedMenuBarValues(
                cpuAvailable: true, cpuUsage: 100,
                gpuAvailable: true, gpuUsage: 99.6,
                memoryAvailable: true, memoryPercent: 100,
                powerAvailable: true, powerSourceLabel: "System",
                powerWatts: 65.04,
                networkRateAvailable: true,
                netInBps: 1_073_741_824 * 0.95 - 1,
                netOutBps: 1.5 * 1_073_741_824,
                diskIORateAvailable: true,
                diskReadBps: 1_073_741_824 * 0.95 - 1,
                // 972.8 MiB exactly is the 0.95 GiB promotion
                // threshold, so the widest M value is 1 below it.
                diskWriteBps: 1_073_741_824 * 0.95 - 1)
              == DetailedMenuBarValues(
                    cpu: "100%", gpu: "100%", ram: "100%",
                    powerLabel: "SYS", power: "65.0W",
                    netDown: "972.8M", netUp: "1.5G",
                    diskRead: "972.8M", diskWrite: "972.8M"),
              "detailed menu bar extreme values")
        check(detailedMenuBarValues(
                cpuAvailable: true, cpuUsage: 0.4,
                gpuAvailable: false, gpuUsage: 50,
                memoryAvailable: true, memoryPercent: 99.6,
                powerAvailable: true, powerSourceLabel: "SoC",
                powerWatts: 0.04,
                networkRateAvailable: false, netInBps: 5000, netOutBps: 5000,
                diskIORateAvailable: true,
                diskReadBps: -1, diskWriteBps: 0)
              == DetailedMenuBarValues(
                    cpu: "0%", gpu: "--", ram: "100%",
                    powerLabel: "SOC", power: "0.0W",
                    netDown: "--", netUp: "--",
                    diskRead: "--", diskWrite: "0B"),
              "detailed menu bar mixed availability, SoC label")
        check(detailedMenuBarValues(
                cpuAvailable: false, cpuUsage: 0,
                gpuAvailable: false, gpuUsage: 0,
                memoryAvailable: false, memoryPercent: 0,
                powerAvailable: false, powerSourceLabel: "System",
                powerWatts: 3.5,
                networkRateAvailable: false, netInBps: 0, netOutBps: 0,
                diskIORateAvailable: false, diskReadBps: 0, diskWriteBps: 0)
              .powerLabel == "PWR",
              "detailed menu bar unavailable power label stays PWR")
        check(compactMenuBarRate(.infinity) == "--", "menu rate infinite")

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
              && thermalEvents.first?.severity == 1,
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
              && criticalEvents.first?.severity == 2,
              "thermal critical escalates through cooldown")
        // Re-arm on nominal, then serious again inside the cooldown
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
              && diskEvents.first?.message.contains("91%") == true,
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
              && smartEvents.first?.category == .smart,
              "smart OK to not-OK fires")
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
