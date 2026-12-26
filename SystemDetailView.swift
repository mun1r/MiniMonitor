import AppKit

// MARK: - Per-core CPU mini bar grid

/// Compact horizontal strip of vertical per-core utilization bars.
/// Adapts automatically to any core count (8, 10, 12, 16, etc.) inside
/// the fixed 286 pt popover width without extra rows or horizontal jitter.
private final class CoreUsageGridView: NSView {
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
        } else {
            let summary = usages.enumerated().map { idx, val in
                val.isFinite ? format("Core %d %.0f%%", idx + 1, val)
                    : format("Core %d unavailable", idx + 1)
            }.joined(separator: ", ")
            setAccessibilityValue(summary)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = usages.count
        let trackColor = NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.08, increased: 0.18))
        guard count > 0 else {
            let emptyPath = NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3)
            trackColor.setFill()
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
        let totalGap = gap * CGFloat(count - 1)
        let barWidth = max(2, (bounds.width - totalGap) / CGFloat(count))
        let radius = min(2.5, barWidth * 0.4)

        for i in 0..<count {
            let x = CGFloat(i) * (barWidth + gap)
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

            guard usages[i].isFinite else {
                let dash = NSBezierPath()
                dash.move(to: NSPoint(x: trackRect.minX, y: trackRect.midY))
                dash.line(to: NSPoint(x: trackRect.maxX, y: trackRect.midY))
                Theme.secondaryText.setStroke()
                dash.lineWidth = 1
                dash.stroke()
                continue
            }
            let pct = min(max(usages[i] / 100.0, 0.0), 1.0)
            let fillH = max(pct > 0.01 ? 2 : 0, bounds.height * CGFloat(pct))
            if fillH > 0 {
                let fillRect = NSRect(x: x, y: 0, width: barWidth, height: fillH)
                let color: NSColor = pct >= 0.90 ? Theme.hot
                    : pct >= 0.70 ? Theme.warn : Theme.cpu
                color.setFill()
                NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).fill()
            }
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

    init(width: CGFloat) {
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

        coreCountLabel = makeLabel("Per-core usage", font: .systemFont(ofSize: 11), color: Theme.secondaryText)
        coreGrid = CoreUsageGridView()
        coreGrid.constrain(width: width, height: 22)

        var procRows: [(row: NSStackView, name: NSTextField, pct: NSTextField)] = []
        for _ in 0..<Int(MM_MAX_TOP_PROCESSES) {
            let nameLbl = makeLabel("", font: .systemFont(ofSize: 11), color: .labelColor)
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
        topProcEmptyLabel = makeLabel("Process samples unavailable",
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
        coreCountLabel.setText(cores.isEmpty ? "Per-core usage" : "Per-core usage (\(cores.count) cores)")
        coreGrid.update(usages: cores)

        let procs = m.topProcessList
        if !m.topProcessesAvailable {
            topProcEmptyLabel.setText("Process samples unavailable")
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

// MARK: - Memory detail view (Activity Monitor terminology)

final class MemoryDetailView: NSView {
    private let pressureBadge: BadgePillView
    private let memUsedLabel: NSTextField
    private let memTotalLabel: NSTextField
    private let memAppLabel: NSTextField
    private let memWiredLabel: NSTextField
    private let memCompLabel: NSTextField
    private let memCacheLabel: NSTextField
    private let memSwapLabel: NSTextField
    private let memSwapAllocatedLabel: NSTextField
    private let memChart: SparklineView

    init(width: CGFloat) {
        pressureBadge = BadgePillView(text: "● Unknown", textColor: Theme.secondaryText)
        let (physicalRow, physicalLbl) = makeKeyValueRow(key: "Physical Memory", value: "N/A", width: width)
        let (usedRow, usedLbl) = makeKeyValueRow(key: "Memory Used", value: "N/A", width: width)
        let (appRow, appLbl) = makeKeyValueRow(key: "App Memory", value: "N/A", width: width)
        let (wiredRow, wiredLbl) = makeKeyValueRow(key: "Wired Memory", value: "N/A", width: width)
        let (compRow, compLbl) = makeKeyValueRow(key: "Compressed", value: "N/A", width: width)
        let (cacheRow, cacheLbl) = makeKeyValueRow(key: "Cached Files", value: "N/A", width: width)
        let (swapRow, swapLbl) = makeKeyValueRow(key: "Swap Used", value: "N/A", width: width)
        let (swapAllocatedRow, swapAllocatedLbl) = makeKeyValueRow(key: "Swap Allocated", value: "N/A", width: width)
        memTotalLabel = physicalLbl
        memUsedLabel = usedLbl
        memAppLabel = appLbl
        memWiredLabel = wiredLbl
        memCompLabel = compLbl
        memCacheLabel = cacheLbl
        memSwapLabel = swapLbl
        memSwapAllocatedLabel = swapAllocatedLbl

        memChart = SparklineView()
        memChart.lineColor = Theme.memory
        memChart.spanLabel = "2m"
        memChart.showScaleLabel = true
        memChart.setAccessibilityLabel("Memory usage history, scale 0 to 100 percent")

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let pressureRow = makeRow([
            makeLabel("Memory Pressure", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText),
            NSView(), pressureBadge
        ], width: width)
        memChart.constrain(width: width, height: 42)
        let stack = makeStack(
            [pressureRow, physicalRow, usedRow, memChart,
             makeDetailDivider(width: width),
             appRow, wiredRow, compRow, cacheRow, swapRow, swapAllocatedRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        let pressure = m.memoryAvailable ? m.memoryPressureText : "Unavailable"
        let pColor: NSColor = !m.memoryAvailable || pressure == "Unknown"
            ? Theme.secondaryText
            : pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : Theme.good
        pressureBadge.label.setText("● \(pressure)")
        pressureBadge.setAccessibilityHelpIfChanged(m.memoryAvailable
            ? nil : "Memory statistics unavailable")
        pressureBadge.label.setColor(pColor)
        pressureBadge.pillColor = pColor.withAlphaComponent(0.16)

        memTotalLabel.setText(m.memoryAvailable ? memoryAmountText(m.memoryTotalGB) : "N/A")
        memUsedLabel.setText(m.memoryAvailable ? memoryAmountText(m.memoryUsedGB) : "N/A")
        memAppLabel.setText(m.memoryAvailable ? memoryAmountText(m.memAppGB) : "N/A")
        memWiredLabel.setText(m.memoryAvailable ? memoryAmountText(m.memWiredGB) : "N/A")
        memCompLabel.setText(m.memoryAvailable ? memoryAmountText(m.memCompressedGB) : "N/A")
        memCacheLabel.setText(m.memoryAvailable ? memoryAmountText(m.memCachedGB) : "N/A")
        memSwapLabel.setAccessibilityHelpIfChanged(!m.swapAvailable
            ? "Swap statistics unavailable"
            : m.swapUsedGB > 0
                ? "macOS may keep inactive pages in swap even while memory pressure is Normal"
                : nil)
        memSwapLabel.setText(m.swapAvailable ? memoryAmountText(m.swapUsedGB) : "N/A")
        memSwapAllocatedLabel.setText(m.swapAvailable ? memoryAmountText(m.swapTotalGB) : "N/A")
        memChart.update(values: m.memPoints)
    }
}
