import AppKit
import IOKit

// MARK: - Per-core CPU mini bar grid

/// Compact horizontal strip of vertical per-core utilization bars.
/// Adapts automatically to any core count (8, 10, 12, 16, etc.) inside
/// the fixed 286 pt popover width without extra rows or horizontal jitter.
/// When hardware-reported E/P cluster metadata matches the logical core
/// count, efficiency cores appear on the left and performance cores on
/// the right with a subtle divider and track tint.
private final class CoreUsageGridView: NSView {
    var coreClusters: [CPUCoreCluster] = []
    private var usages: [Double] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Per-core CPU usage")
        setAccessibilityValue("Unavailable")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func update(usages: [Double]) {
        guard !historyValuesEqual(self.usages, usages) else { return }
        self.usages = usages
        if usages.isEmpty {
            setAccessibilityValue("Unavailable")
        } else if let layout = cpuCoreClusterLayout(clusters: coreClusters, totalCores: usages.count) {
            let summary = layout.orderedIndices.enumerated().map { position, coreIndex in
                let val = usages[coreIndex]
                let isEfficiency = position < layout.efficiencyCount
                let label = isEfficiency
                    ? "Efficiency core \(position + 1)"
                    : "Performance core \(position - layout.efficiencyCount + 1)"
                return val.isFinite ? format("%@ %.0f%%", label, val)
                    : "\(label) unavailable"
            }.joined(separator: ", ")
            setAccessibilityValue(summary)
        } else {
            let summary = usages.enumerated().map { idx, val in
                val.isFinite ? format("Core %d %.0f%%", idx + 1, val)
                    : format("Core %d unavailable", idx + 1)
            }.joined(separator: ", ")
            setAccessibilityValue(summary)
        }
        needsDisplay = true
    }

    private func drawBar(x: CGFloat, barWidth: CGFloat, radius: CGFloat,
                         usage: Double, trackColor: NSColor, fillColor: NSColor) {
        let trackRect = NSRect(x: x, y: 0, width: barWidth, height: bounds.height)
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)
        trackColor.setFill()
        trackPath.fill()
        if Theme.increaseContrast {
            let borderRadius = max(0, radius - 0.5)
            let borderPath = NSBezierPath(
                roundedRect: trackRect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: borderRadius, yRadius: borderRadius)
            NSColor.labelColor.withAlphaComponent(0.35).setStroke()
            borderPath.lineWidth = 1
            borderPath.stroke()
        }

        guard usage.isFinite else {
            let dash = NSBezierPath()
            dash.move(to: NSPoint(x: trackRect.minX, y: trackRect.midY))
            dash.line(to: NSPoint(x: trackRect.maxX, y: trackRect.midY))
            Theme.secondaryText.setStroke()
            dash.lineWidth = 1
            dash.stroke()
            return
        }
        let pct = min(max(usage / 100.0, 0.0), 1.0)
        let fillH = max(pct > 0.01 ? 2 : 0, bounds.height * CGFloat(pct))
        if fillH > 0 {
            let fillRect = NSRect(x: x, y: 0, width: barWidth, height: fillH)
            let color: NSColor = pct >= 0.90 ? Theme.hot
                : pct >= 0.70 ? Theme.warn : fillColor
            color.setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).fill()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = usages.count
        let neutralTrack = NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.08, increased: 0.18))
        guard count > 0 else {
            let emptyPath = NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3)
            neutralTrack.setFill()
            emptyPath.fill()
            if Theme.increaseContrast {
                let borderPath = NSBezierPath(
                    roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: 2.5, yRadius: 2.5)
                NSColor.labelColor.withAlphaComponent(0.35).setStroke()
                borderPath.lineWidth = 1
                borderPath.stroke()
            }
            return
        }

        let gap: CGFloat = count > 16 ? 2 : 3
        if let layout = cpuCoreClusterLayout(clusters: coreClusters, totalCores: count) {
            let clusterGap: CGFloat = 10
            let eCount = layout.efficiencyCount
            let pCount = layout.performanceCount
            let totalBarGaps = gap * CGFloat(max(0, eCount - 1) + max(0, pCount - 1))
            let barWidth = max(2, (bounds.width - totalBarGaps - clusterGap) / CGFloat(count))
            let radius = min(2.5, barWidth * 0.4)
            let eTrack = NSColor.labelColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.07, increased: 0.16))
            let pTrack = Theme.cpu.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.13, increased: 0.22))
            let eFill = Theme.cpu.withAlphaComponent(0.70)

            var x: CGFloat = 0
            for i in 0..<eCount {
                drawBar(x: x, barWidth: barWidth, radius: radius,
                        usage: usages[layout.orderedIndices[i]],
                        trackColor: eTrack, fillColor: eFill)
                x += barWidth + (i == eCount - 1 ? 0 : gap)
            }

            let dividerX = floor(x + clusterGap * 0.5) + 0.5
            let divider = NSBezierPath()
            divider.move(to: NSPoint(x: dividerX, y: 2))
            divider.line(to: NSPoint(x: dividerX, y: max(2, bounds.height - 2)))
            NSColor.labelColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.16, increased: 0.36)).setStroke()
            divider.lineWidth = 1
            divider.stroke()

            x += clusterGap
            for i in 0..<pCount {
                drawBar(x: x, barWidth: barWidth, radius: radius,
                        usage: usages[layout.orderedIndices[eCount + i]],
                        trackColor: pTrack, fillColor: Theme.cpu)
                x += barWidth + gap
            }
            return
        }

        let totalGap = gap * CGFloat(count - 1)
        let barWidth = max(2, (bounds.width - totalGap) / CGFloat(count))
        let radius = min(2.5, barWidth * 0.4)
        for i in 0..<count {
            let x = CGFloat(i) * (barWidth + gap)
            drawBar(x: x, barWidth: barWidth, radius: radius,
                    usage: usages[i], trackColor: neutralTrack, fillColor: Theme.cpu)
        }
    }
}

// MARK: - CPU detail view (usage, load average, top processes, uptime)

final class CPUDetailView: NSView {
    private let cpuBar: PillBarView
    private let cpuPctLabel: NSTextField
    private let cpuChart: SparklineView
    private let loadAvgLabel: NSTextField
    private let coreCountLabel: NSTextField
    private let coreGrid: CoreUsageGridView
    private let topProcRows: [(row: NSStackView, name: NSTextField, pct: NSTextField)]
    private let topProcEmptyLabel: NSTextField

    private let uptimeLabel: NSTextField
    private let efficiencyCoreCount: Int
    private let performanceCoreCount: Int

    private static func sysctlInt(_ name: String) -> Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size,
              value > 0 else { return 0 }
        return Int(value)
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
        buffer[buffer.count - 1] = 0
        return String(cString: buffer)
    }

    private static func detectEPClusterCounts() -> (efficiency: Int, performance: Int) {
        var efficiency = 0
        var performance = 0
        let levelCount = sysctlInt("hw.nperflevels")
        for level in 0..<min(levelCount, 4) {
            let name = sysctlString("hw.perflevel\(level).name").lowercased()
            let count = sysctlInt("hw.perflevel\(level).logicalcpu")
            if name.hasPrefix("efficiency") {
                efficiency += count
            } else if name.hasPrefix("performance") {
                performance += count
            }
        }
        return (efficiency, performance)
    }

    private static func readIORegistryUInt32(_ entry: io_registry_entry_t, key: String) -> UInt32? {
        guard let raw = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let number = raw as? NSNumber {
            guard number.int64Value >= 0, number.int64Value <= Int64(UInt32.max) else { return nil }
            return number.uint32Value
        }
        if let data = raw as? Data, data.count == 4 {
            return UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        }
        return nil
    }

    private static func readIORegistryClusterType(_ entry: io_registry_entry_t) -> CPUCoreCluster? {
        guard let raw = IORegistryEntryCreateCFProperty(
            entry, "cluster-type" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        let text: String
        if let str = raw as? String {
            text = str
        } else if let data = raw as? Data {
            text = String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self)
        } else {
            return nil
        }
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "E": return .efficiency
        case "P": return .performance
        default:  return nil
        }
    }

    /// Reads per-CPU cluster membership from IORegistry (`AppleARMCPU`) once at view
    /// creation. Returns empty if metadata is incomplete or non-contiguous.
    private static func detectCoreClusters() -> [CPUCoreCluster] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("AppleARMCPU"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var byCPU: [Int: CPUCoreCluster] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let cpuID = readIORegistryUInt32(service, key: "logical-cpu-id"),
                  let cluster = readIORegistryClusterType(service) else {
                continue
            }
            let index = Int(cpuID)
            if byCPU[index] != nil { return [] }
            byCPU[index] = cluster
        }
        guard !byCPU.isEmpty else { return [] }
        var ordered: [CPUCoreCluster] = []
        ordered.reserveCapacity(byCPU.count)
        for index in 0..<byCPU.count {
            guard let cluster = byCPU[index] else { return [] }
            ordered.append(cluster)
        }
        return ordered
    }

    init(width: CGFloat) {
        let clusters = Self.detectEPClusterCounts()
        efficiencyCoreCount = clusters.efficiency
        performanceCoreCount = clusters.performance

        cpuBar = PillBarView()
        cpuBar.fillColor = Theme.cpu
        cpuBar.setAccessibilityLabel("CPU Usage")
        cpuBar.accessibilityValueSuffix = "%"
        cpuPctLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        cpuPctLabel.alignment = .right
        cpuChart = SparklineView()
        cpuChart.lineColor = Theme.cpu
        cpuChart.spanLabel = "2m"
        cpuChart.showScaleLabel = true
        cpuChart.setAccessibilityLabel("CPU history, scale 0 to 100 percent")

        let (loadRow, loadLbl) = makeKeyValueRow(key: "Load Average (1/5/15m)", value: "-- · -- · --", width: width)
        loadAvgLabel = loadLbl

        coreCountLabel = makeLabel("Per-Core Usage", font: .systemFont(ofSize: 11), color: Theme.secondaryText)
        coreGrid = CoreUsageGridView()
        coreGrid.coreClusters = Self.detectCoreClusters()
        coreGrid.constrain(width: width, height: 22)

        var procRows: [(row: NSStackView, name: NSTextField, pct: NSTextField)] = []
        for _ in 0..<Int(MM_MAX_TOP_PROCESSES) {
            let nameLbl = makeLabel("", font: .systemFont(ofSize: 11), color: .labelColor)
            nameLbl.usesSingleLineMode = true
            nameLbl.lineBreakMode = .byTruncatingTail
            nameLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let pctLbl = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                                   color: Theme.secondaryText)
            pctLbl.alignment = .right
            pctLbl.setContentHuggingPriority(.required, for: .horizontal)
            pctLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = makeRow([nameLbl, NSView(), pctLbl], width: width, spacing: 6)
            row.isHidden = true
            procRows.append((row, nameLbl, pctLbl))
        }
        topProcRows = procRows
        topProcEmptyLabel = makeLabel("Sampling processes…",
                                      font: .systemFont(ofSize: 11),
                                      color: Theme.tertiaryText)

        uptimeLabel = makeLabel("Up for --", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                                color: Theme.secondaryText)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let cpuLabel = makeLabel("CPU Usage", font: .systemFont(ofSize: 12.5, weight: .medium))
        cpuLabel.constrain(width: 69)
        cpuBar.constrain(width: width - 135, height: 6)
        let cpuBarRow = makeRow([cpuLabel, cpuBar, NSView(), cpuPctLabel], width: width, spacing: 6)

        cpuChart.constrain(width: width, height: 42)

        let topProcTitle = makeSectionTitle("Top CPU Processes")
        let unitLabel = makeLabel("100% = 1 core",
                                  font: .systemFont(ofSize: 10.5),
                                  color: Theme.secondaryText)
        unitLabel.setAccessibilityLabel("100 percent equals one logical CPU core. Multi-core processes may exceed 100 percent.")
        let topProcHeader = makeRow([topProcTitle, NSView(), unitLabel], width: width)
        var procViews: [NSView] = [topProcHeader, topProcEmptyLabel]
        procViews.append(contentsOf: topProcRows.map { $0.row })
        let topProcStack = makeStack(procViews, orientation: .vertical, alignment: .leading, spacing: 3)

        let uptimeRow = makeStack(
            [Symbol.iconView(name: "clock", color: Theme.secondaryText, size: 12), uptimeLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let stack = makeStack(
            [cpuBarRow, cpuChart, loadRow, coreCountLabel, coreGrid,
             makeDetailDivider(width: width), topProcStack,
             makeDetailDivider(width: width), uptimeRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        cpuBar.update(progress: m.cpuUsage / 100.0, available: m.cpuAvailable)
        cpuPctLabel.setText(m.cpuAvailable ? percentText(m.cpuUsage, detail: true) : "N/A")
        cpuPctLabel.setAccessibilityHelpIfChanged(m.cpuAvailable ? nil : "CPU counters unavailable")
        cpuChart.update(values: m.cpuPoints)

        if let la = m.loadAverages {
            loadAvgLabel.setText(format("%.2f · %.2f · %.2f", la.0, la.1, la.2))
        } else {
            loadAvgLabel.setText("N/A")
        }

        let cores = m.cpuCoreUsages
        coreCountLabel.setText(
            cpuCoreClusterHeader(totalCores: cores.count,
                                 efficiencyCores: efficiencyCoreCount,
                                 performanceCores: performanceCoreCount))
        coreGrid.update(usages: cores)

        let procs = m.topProcessList
        if !m.topProcessesAvailable {
            topProcEmptyLabel.setText("Sampling processes…")
            topProcEmptyLabel.setAccessibilityHelpIfChanged(
                "Waiting for a process CPU baseline, or process counters could not be read")
            topProcEmptyLabel.isHidden = false
            for entry in topProcRows { entry.row.isHidden = true }
        } else if procs.isEmpty {
            topProcEmptyLabel.setText("No active sampled processes")
            topProcEmptyLabel.setAccessibilityHelpIfChanged(nil)
            topProcEmptyLabel.isHidden = false
            for entry in topProcRows { entry.row.isHidden = true }
        } else {
            topProcEmptyLabel.isHidden = true
            for (idx, entry) in topProcRows.enumerated() {
                if idx < procs.count {
                    entry.name.setText(procs[idx].name)
                    entry.pct.setText(format("%.1f%%", procs[idx].cpuPercent))
                    entry.row.isHidden = false
                } else {
                    entry.row.isHidden = true
                }
            }
        }

        uptimeLabel.setText("Up for \(formatUptime(ProcessInfo.processInfo.systemUptime))")
    }
}
