import AppKit

// MARK: - 1. System detail view (charts, Memory breakdown, Uptime)

final class SystemDetailView: NSView {
    private let cpuBar: PillBarView
    private let cpuPctLabel: NSTextField
    private let cpuChart: SparklineView
    private let gpuBar: PillBarView
    private let gpuPctLabel: NSTextField
    private let gpuChart: SparklineView
    private let pressureBadge: BadgePillView
    private let memTotalLabel: NSTextField
    private let memAppLabel: NSTextField
    private let memWiredLabel: NSTextField
    private let memCompLabel: NSTextField
    private let memCacheLabel: NSTextField
    private let memSwapLabel: NSTextField
    private let memChart: SparklineView
    private let uptimeLabel: NSTextField

    init(width: CGFloat) {
        cpuBar = PillBarView()
        cpuBar.fillColor = Theme.cpu
        cpuBar.setAccessibilityLabel("CPU utilization")
        cpuBar.accessibilityValueSuffix = "%"
        cpuPctLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        cpuPctLabel.alignment = .right
        cpuChart = SparklineView()
        cpuChart.lineColor = Theme.cpu
        cpuChart.spanLabel = "2m"
        cpuChart.showScaleLabel = true
        cpuChart.setAccessibilityLabel("CPU history, scale 0 to 100 percent")

        gpuBar = PillBarView()
        gpuBar.fillColor = Theme.gpu
        gpuBar.setAccessibilityLabel("GPU utilization")
        gpuBar.accessibilityValueSuffix = "%"
        gpuPctLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        gpuPctLabel.alignment = .right
        gpuChart = SparklineView()
        gpuChart.lineColor = Theme.gpu
        gpuChart.spanLabel = "2m"
        gpuChart.showScaleLabel = true
        gpuChart.setAccessibilityLabel("GPU history, scale 0 to 100 percent")

        pressureBadge = BadgePillView(text: "● Unknown", textColor: Theme.secondaryText)
        memTotalLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        memTotalLabel.alignment = .right

        let (appRow, appLbl) = makeKeyValueRow(key: "App", value: "N/A", width: width)
        let (wiredRow, wiredLbl) = makeKeyValueRow(key: "Wired", value: "N/A", width: width)
        let (compRow, compLbl) = makeKeyValueRow(key: "Compressed", value: "N/A", width: width)
        let (cacheRow, cacheLbl) = makeKeyValueRow(key: "Cached files", value: "N/A", width: width)
        let (swapRow, swapLbl) = makeKeyValueRow(key: "Swap used", value: "N/A", width: width)
        memAppLabel = appLbl
        memWiredLabel = wiredLbl
        memCompLabel = compLbl
        memCacheLabel = cacheLbl
        memSwapLabel = swapLbl

        memChart = SparklineView()
        memChart.lineColor = Theme.memory
        memChart.spanLabel = "2m"
        memChart.showScaleLabel = true
        memChart.setAccessibilityLabel("Memory history, scale 0 to 100 percent")

        uptimeLabel = makeLabel("Up for --", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                                color: Theme.secondaryText)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let cpuLabel = makeLabel("CPU", font: .systemFont(ofSize: 12.5, weight: .medium))
        cpuLabel.constrain(width: 36)
        cpuBar.constrain(width: width - 102, height: 6)
        let cpuBarRow = makeRow([cpuLabel, cpuBar, NSView(), cpuPctLabel], width: width, spacing: 6)

        cpuChart.constrain(width: width, height: 44)

        let gpuLabel = makeLabel("GPU", font: .systemFont(ofSize: 12.5, weight: .medium))
        gpuLabel.constrain(width: 36)
        gpuBar.constrain(width: width - 102, height: 6)
        let gpuBarRow = makeRow([gpuLabel, gpuBar, NSView(), gpuPctLabel], width: width, spacing: 6)

        gpuChart.constrain(width: width, height: 44)

        let memTitle = makeSectionTitle("Memory")
        let memPressureLeft = makeStack(
            [makeLabel("Pressure", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText),
             pressureBadge],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let memTopRow = makeRow([memPressureLeft, NSView(), memTotalLabel], width: width)

        memChart.constrain(width: width, height: 42)

        let uptimeRow = makeStack(
            [Symbol.iconView(name: "clock", color: Theme.secondaryText, size: 12), uptimeLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let stack = makeStack(
            [cpuBarRow, cpuChart, gpuBarRow, gpuChart, makeDetailDivider(width: width),
             memTitle, memTopRow, appRow, wiredRow, compRow, cacheRow, swapRow, memChart,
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

        gpuBar.update(progress: m.gpuUsage / 100.0, available: m.gpuAvailable)
        gpuPctLabel.setText(m.gpuAvailable ? percentText(m.gpuUsage, detail: true) : "N/A")
        gpuPctLabel.setAccessibilityHelpIfChanged(m.gpuAvailable ? nil : "GPU utilization unavailable")
        gpuChart.update(values: m.gpuPoints)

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

        memTotalLabel.setText(m.memoryAvailable
            ? memoryText(usedGB: m.memoryUsedGB, totalGB: m.memoryTotalGB,
                         detail: true) : "N/A")
        memAppLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memAppGB) : "N/A")
        memWiredLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memWiredGB) : "N/A")
        memCompLabel.setText(m.memoryAvailable
            ? (m.memCompressedGB < 1.0
                ? format("%.0f MB", m.memCompressedGB * 1024.0)
                : format("%.2f GB", m.memCompressedGB)) : "N/A")
        memCacheLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memCachedGB) : "N/A")
        memSwapLabel.setAccessibilityHelpIfChanged(!m.swapAvailable
            ? "Swap statistics unavailable"
            : m.swapUsedGB > 0.001
                ? "macOS may keep inactive pages in swap even while memory pressure is Normal"
                : nil)
        memSwapLabel.setText(!m.swapAvailable ? "N/A"
            : m.swapUsedGB > 0.001
                ? format("%.2f / %.1f GB", m.swapUsedGB, m.swapTotalGB)
                : "Zero KB")
        memChart.update(values: m.memPoints)
        uptimeLabel.setText("Up for \(formatUptime(ProcessInfo.processInfo.systemUptime))")
    }
}
