import AppKit

// MARK: - Memory detail view (Activity Monitor terminology)

final class MemoryDetailView: NSView {
    var onOpenTopProcesses: (() -> Void)?

    private let pressureSection: ClickableSectionView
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

    var pressureControl: NSView { pressureSection }

    init(width: CGFloat) {
        pressureBadge = BadgePillView(text: "● Unknown", textColor: Theme.secondaryText)
        let pressureTrailing = makeStack([pressureBadge, makeChevron()],
                                         orientation: .horizontal, alignment: .centerY, spacing: 6)
        let pressureContent = makeRow([
            makeLabel("Memory Pressure", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText),
            NSView(), pressureTrailing
        ], width: width)
        var openAction: (() -> Void)?
        pressureSection = ClickableSectionView(content: pressureContent) {
            openAction?()
        }
        pressureSection.setAccessibilityLabel("Memory Pressure")
        pressureSection.setAccessibilityHelp("Opens top 10 memory processes by physical footprint")
        pressureSection.setAccessibilityValueIfChanged("Unknown, opens top 10 memory processes")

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
        openAction = { [weak self] in self?.onOpenTopProcesses?() }

        memChart.constrain(width: width, height: 42)
        let stack = makeStack(
            [pressureSection, physicalRow, usedRow, memChart,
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
        pressureBadge.label.setColor(pColor)
        pressureBadge.pillColor = pColor.withAlphaComponent(0.16)
        pressureSection.setAccessibilityValueIfChanged("\(pressure), opens top 10 memory processes")
        pressureSection.setAccessibilityHelpIfChanged(m.memoryAvailable
            ? "Opens top 10 memory processes by physical footprint"
            : "Memory statistics unavailable. Click to open top 10 memory processes.")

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
