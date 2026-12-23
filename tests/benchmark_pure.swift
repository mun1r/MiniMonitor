import Foundation

// Optional micro-benchmark for the chart layout path, compiled
// with PureLogic.swift. Deliberately NOT part of run_tests.sh:
// timing assertions would be flaky, and this exists to compare
// before/after on Khan's Mac, not to gate builds.
//
//   swiftc -O PureLogic.swift tests/benchmark_pure.swift \
//       -o /tmp/minimonitor-bench && /tmp/minimonitor-bench
//
// It measures the pure segment construction only (60-point
// history, the production size), not AppKit drawing or sampling.
// The "legacy" variants reproduce the pre-optimization nested
// constructions so the comparison is same-machine, same-data.

@main
enum PureBenchmark {
    static func main() {
        // Deterministic 60-point history with NaN gaps, shaped
        // like a real CPU/GPU history.
        var values: [Double] = []
        var state: UInt64 = 0x9E3779B97F4A7C15
        for index in 0..<60 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Double(state >> 33) / Double(1 << 31)
            values.append(index % 17 == 8 ? .nan : unit * 100)
        }
        let secondary = values.map { $0.isFinite ? $0 * 0.4 : $0 }

        let iterations = 200_000

        func bench(_ name: String, _ body: () -> Double) {
            var checksum = 0.0
            for _ in 0..<2_000 { checksum += body() }
            var best = Double.greatestFiniteMagnitude
            for _ in 0..<5 {
                let start = Date()
                for _ in 0..<iterations { checksum += body() }
                best = min(best, Date().timeIntervalSince(start))
            }
            let nsPerOp = best / Double(iterations) * 1_000_000_000
            print(String(format: "%@: %.0f ns/op (checksum %.1f)",
                         name, nsPerOp, checksum))
        }

        // Current production layout: one traversal, flat arrays.
        bench("chartPlot (current)") {
            let plot = chartPlot(values: values, maxValue: 100,
                                 plotRight: 297, step: 5, padBottom: 3,
                                 usableHeight: 40)
            return Double(plot.points.count)
                + (plot.points.last?.x ?? 0)
                + Double(plot.segmentStarts.count)
        }

        // Legacy SparklineView: two traversals building nested
        // segment arrays (plain, then indexed).
        bench("sparkline layout (legacy)") {
            var segments: [[(x: Double, y: Double)]] = []
            var current: [(x: Double, y: Double)] = []
            for (index, value) in values.enumerated() {
                guard value.isFinite else {
                    if !current.isEmpty {
                        segments.append(current)
                        current = []
                    }
                    continue
                }
                let norm = min(max(value / 100, 0), 1)
                current.append((297 - Double(values.count - 1 - index) * 5,
                                3 + norm * 40))
            }
            if !current.isEmpty { segments.append(current) }
            var indexed: [[(index: Int, x: Double, y: Double)]] = []
            var currentIndexed: [(index: Int, x: Double, y: Double)] = []
            for (index, value) in values.enumerated() {
                guard value.isFinite else {
                    if !currentIndexed.isEmpty {
                        indexed.append(currentIndexed)
                        currentIndexed = []
                    }
                    continue
                }
                let norm = min(max(value / 100, 0), 1)
                currentIndexed.append(
                    (index, 297 - Double(values.count - 1 - index) * 5,
                     3 + norm * 40))
            }
            if !currentIndexed.isEmpty { indexed.append(currentIndexed) }
            return Double(segments.count + indexed.count)
                + (indexed.last?.last?.x ?? 0)
        }

        // Legacy DualSparklineView: enumerated().reduce(into:)
        // nested arrays, plus the concatenated ceiling input.
        bench("dual layout + ceiling (legacy)") {
            let ceiling = chartCeiling(values: values + secondary,
                                       floor: 20_480)
            let segments = values.enumerated()
                .reduce(into: [[(x: Double, y: Double)]]()) { result, item in
                    let (index, value) = item
                    guard value.isFinite else {
                        if result.last?.isEmpty == false { result.append([]) }
                        return
                    }
                    let norm = min(max(value / ceiling, 0), 1)
                    let point = (297 - Double(values.count - 1 - index) * 5,
                                 4 + norm * 40)
                    if result.isEmpty { result.append([point]) }
                    else { result[result.count - 1].append(point) }
                }
            return ceiling + Double(segments.count)
        }

        bench("dual layout + ceiling (current)") {
            let ceiling = chartCeiling(primary: values,
                                       secondary: secondary,
                                       floor: 20_480)
            let plot = chartPlot(values: values, maxValue: ceiling,
                                 plotRight: 297, step: 5, padBottom: 4,
                                 usableHeight: 40)
            return ceiling + Double(plot.segmentStarts.count)
        }

        bench("historyValuesEqual 60pt") {
            historyValuesEqual(values, values) ? 1 : 0
        }
    }
}
