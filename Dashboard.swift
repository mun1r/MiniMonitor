import AppKit

// MARK: - Super-compact overview + 4 clickable detail pages

final class DashboardViewController: NSViewController {
    var onOpenActivityMonitor: (() -> Void)?
    var onProcessesToggled: ((Bool) -> Void)?
    var onPageChanged: ((DetailPage) -> Void)?
    var onLayoutChanged: (() -> Void)?

    private(set) var processesVisible = false
    private(set) var currentPage: DetailPage = .overview

    private let innerWidth: CGFloat = 286

    // Mac mini M4 SoC package power thresholds (tune to your own idle/load measurements).
    private let socPowerWarnW: Double = 18.0
    private let socPowerHotW: Double = 28.0

    private var scrollView: NSScrollView!
    private var docView: FlippedView!
    private var overviewHeaderLeft: NSStackView!
    private var detailHeaderLeft: NSStackView!
    private var detailTitleLabel: NSTextField!
    private var listButton: HoverButton!
    private var overviewBody: NSStackView!
    private var detailContainer: NSStackView!
    private var lastSnapshot: MMMonitorSnapshot?

    private var systemDetailView: SystemDetailView?
    private var networkDetailView: NetworkDetailView?
    private var diskDetailView: DiskDetailView?
    private var powerDetailView: PowerDetailView?

    // Compact overview rows
    private var cpuValueLabel: NSTextField!
    private var cpuChart: SparklineView!

    private var gpuValueLabel: NSTextField!
    private var gpuChart: SparklineView!

    private var memValueLabel: NSTextField!
    private var memChart: SparklineView!

    private var netValueLabel: NSTextField!
    private var netSubLabel: NSTextField!

    private var diskValueLabel: NSTextField!
    private var diskBar: PillBarView!

    private var powerIcon: NSImageView!
    private var powerValueLabel: NSTextField!
    private var powerSubLabel: NSTextField!

    private var processDrawer: NSStackView!
    private var cpuRows: [ProcessRow] = []
    private var ramRows: [ProcessRow] = []

    init() {
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var preferredContentSizeForPopover: NSSize {
        if !isViewLoaded { _ = view }
        docView.layoutSubtreeIfNeeded()
        let size = docView.fittingSize
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    func setVerticalScrollingEnabled(_ enabled: Bool) {
        guard isViewLoaded, let scrollView else { return }
        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
        }
        if scrollView.hasVerticalScroller != enabled {
            scrollView.hasVerticalScroller = enabled
        }
        scrollView.verticalScrollElasticity = enabled ? .automatic : .none
        if !enabled {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: Layout

    override func loadView() {
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: innerWidth + 32, height: 280))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .followsWindowActiveState

        let outer = makeStack([], orientation: .vertical, alignment: .leading, spacing: 6)
        outer.translatesAutoresizingMaskIntoConstraints = false

        // Header (Overview vs Detail with Back button)
        overviewHeaderLeft = makeStack(
            [Symbol.iconView(name: "waveform.path.ecg", color: .labelColor, size: 14.5),
             makeLabel("MiniMonitor", font: .systemFont(ofSize: 14.5, weight: .semibold))],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let backButton = HoverButton(
            title: " Back",
            image: Symbol.image(name: "chevron.left", size: 11, weight: .semibold) ?? NSImage(),
            target: self,
            action: #selector(backClicked))
        backButton.isBordered = false
        backButton.imagePosition = .imageLeading
        backButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        backButton.horizontalPadding = 7
        backButton.verticalPadding = 3
        backButton.contentTintColor = .labelColor
        backButton.toolTip = "Back to overview"

        detailTitleLabel = makeLabel("System", font: .systemFont(ofSize: 14, weight: .semibold))
        detailHeaderLeft = makeStack([backButton, detailTitleLabel],
                                     orientation: .horizontal, alignment: .centerY, spacing: 8)
        detailHeaderLeft.isHidden = true

        listButton = HoverButton(
            title: " Processes",
            image: Symbol.image(name: "list.bullet.rectangle", size: 11.5, weight: .medium) ?? NSImage(),
            target: self,
            action: #selector(toggleProcessesClicked))
        listButton.isBordered = false
        listButton.imagePosition = .imageLeading
        listButton.font = .systemFont(ofSize: 11, weight: .medium)
        listButton.horizontalPadding = 7
        listButton.verticalPadding = 3
        listButton.contentTintColor = .labelColor
        listButton.toolTip = "Show/hide top CPU and memory processes"
        listButton.setAccessibilityLabel("Toggle top processes")

        let headerRow = makeRow([overviewHeaderLeft, detailHeaderLeft, NSView(), listButton], width: innerWidth)

        // 1: Single clickable System section (CPU + GPU + Memory) -> System detail
        let systemContentWidth = innerWidth - 14
        let cpuLine = compactSparklineLine(icon: "cpu", color: Theme.cpu, title: "CPU",
                                           value: "0%", width: systemContentWidth,
                                           valueLabel: &cpuValueLabel, chart: &cpuChart)
        let gpuLine = compactSparklineLine(icon: "cube", color: Theme.gpu, title: "GPU",
                                           value: "0%", width: systemContentWidth,
                                           valueLabel: &gpuValueLabel, chart: &gpuChart)
        let memLine = compactSparklineLine(icon: "memorychip", color: Theme.memory, title: "Memory",
                                           value: "0.0 / 16 GB", width: systemContentWidth,
                                           valueLabel: &memValueLabel, chart: &memChart)
        let systemLines = makeStack([cpuLine, gpuLine, memLine],
                                    orientation: .vertical, alignment: .leading, spacing: 5)
        let systemSection = ClickableSectionView(
            content: makeRow([systemLines, NSView(), makeChevron()], width: innerWidth)
        ) { [weak self] in
            self?.showPage(.system)
        }

        // 2: Compact Network row (live rates + Eth/Wi-Fi summary) -> Network detail
        let netIcon = Symbol.iconView(name: "globe", color: Theme.network, size: 13)
        let netTitle = makeLabel("Network", font: .systemFont(ofSize: 12.5, weight: .medium))
        netTitle.translatesAutoresizingMaskIntoConstraints = false
        netTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        netValueLabel = makeLabel("↓ 0 B/s · ↑ 0 B/s", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        netSubLabel = makeLabel("Checking…", font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                color: Theme.secondaryText)
        let netTextCol = makeStack([netValueLabel, netSubLabel],
                                   orientation: .vertical, alignment: .leading, spacing: 1)
        let netLeft = makeStack([netIcon, netTitle, netTextCol],
                                orientation: .horizontal, alignment: .centerY, spacing: 6)
        let netRow = ClickableSectionView(content: makeRow([netLeft, NSView(), makeChevron()], width: innerWidth)) { [weak self] in
            self?.showPage(.network)
        }

        // 3: Compact Storage row (free GB + inline pill bar) -> Disk detail
        let diskIcon = Symbol.iconView(name: "internaldrive", color: Theme.storage, size: 13)
        let diskTitle = makeLabel("Storage", font: .systemFont(ofSize: 12.5, weight: .medium))
        diskTitle.translatesAutoresizingMaskIntoConstraints = false
        diskTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        diskValueLabel = makeLabel("0 GB free", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        let diskLeft = makeStack([diskIcon, diskTitle, diskValueLabel],
                                 orientation: .horizontal, alignment: .centerY, spacing: 6)

        diskBar = PillBarView()
        diskBar.fillColor = Theme.storage
        diskBar.setAccessibilityLabel("Storage usage")
        diskBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            diskBar.widthAnchor.constraint(equalToConstant: 64),
            diskBar.heightAnchor.constraint(equalToConstant: 6),
        ])
        let diskRight = makeStack([diskBar, makeChevron()], orientation: .horizontal, alignment: .centerY, spacing: 6)
        let diskRow = ClickableSectionView(content: makeRow([diskLeft, NSView(), diskRight], width: innerWidth)) { [weak self] in
            self?.showPage(.disk)
        }

        // 4: Compact Power & Thermal row -> Power detail
        powerIcon = Symbol.iconView(name: "bolt.fill", color: Theme.good, size: 12.5)
        powerValueLabel = makeLabel("SoC --W", font: .monospacedDigitSystemFont(ofSize: 12, weight: .bold))
        powerSubLabel = makeLabel("--°C · Normal", font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                                  color: Theme.secondaryText)
        let powerLeft = makeStack([powerIcon, powerValueLabel, powerSubLabel],
                                  orientation: .horizontal, alignment: .centerY, spacing: 5)
        let powerRow = ClickableSectionView(content: makeRow([powerLeft, NSView(), makeChevron()], width: innerWidth)) { [weak self] in
            self?.showPage(.power)
        }

        // Top processes drawer (hidden by default: zero process syscalls)
        let cpuColumn = processColumn(title: "TOP CPU", rows: &cpuRows)
        let ramColumn = processColumn(title: "TOP MEMORY", rows: &ramRows)
        let processColumns = makeStack([cpuColumn, ramColumn],
                                       orientation: .horizontal, alignment: .top, spacing: 12)
        processColumns.distribution = .fillEqually
        processColumns.translatesAutoresizingMaskIntoConstraints = false
        processColumns.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        processDrawer = makeStack([makeDivider(), processColumns],
                                  orientation: .vertical, alignment: .leading, spacing: 5)
        processDrawer.isHidden = true

        // Footer
        let activityButton = HoverButton(
            title: " Activity Monitor",
            image: Symbol.image(name: "arrow.up.right.square", size: 12, weight: .regular) ?? NSImage(),
            target: self,
            action: #selector(activityMonitorClicked))
        activityButton.isBordered = false
        activityButton.imagePosition = .imageLeading
        activityButton.font = .systemFont(ofSize: 11.5)
        activityButton.contentTintColor = Theme.secondaryText
        activityButton.toolTip = "Open Activity Monitor"

        let quitButton = HoverButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quitButton.isBordered = false
        quitButton.font = .systemFont(ofSize: 11.5)
        quitButton.contentTintColor = Theme.secondaryText
        quitButton.toolTip = "Quit MiniMonitor"

        let footerRow = makeRow([activityButton, NSView(), quitButton], width: innerWidth)
        let footerDivider = makeDivider()

        overviewBody = makeStack(
            [systemSection,
             makeDivider(), netRow,
             makeDivider(), diskRow,
             makeDivider(), powerRow,
             processDrawer],
            orientation: .vertical, alignment: .leading, spacing: 4)
        overviewBody.translatesAutoresizingMaskIntoConstraints = false

        detailContainer = makeStack([], orientation: .vertical, alignment: .leading, spacing: 0)
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.isHidden = true

        let sections: [NSView] = [headerRow, makeDivider(), overviewBody, detailContainer, footerDivider, footerRow]
        for section in sections {
            outer.addArrangedSubview(section)
        }
        outer.setCustomSpacing(8, after: footerDivider)

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: doc.topAnchor, constant: 9),
            outer.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 16),
            outer.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -16),
            outer.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -10),
        ])
        docView = doc

        let sv = NSScrollView()
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.scrollerStyle = .overlay
        sv.hasVerticalScroller = false
        sv.verticalScrollElasticity = .none
        sv.autohidesScrollers = true
        sv.hasHorizontalScroller = false
        sv.automaticallyAdjustsContentInsets = false
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.documentView = doc
        scrollView = sv

        root.addSubview(sv)
        NSLayoutConstraint.activate([
            sv.topAnchor.constraint(equalTo: root.topAnchor),
            sv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor),
        ])

        view = root
    }

    private func makeDivider() -> HairlineView {
        let line = HairlineView()
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: innerWidth),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
        return line
    }

    private func makeChevron() -> NSTextField {
        let chevron = makeLabel("›", font: .systemFont(ofSize: 13, weight: .semibold), color: Theme.secondaryText)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        return chevron
    }

    private func compactSparklineLine(icon: String,
                                      color: NSColor,
                                      title: String,
                                      value: String,
                                      width: CGFloat,
                                      valueLabel: inout NSTextField!,
                                      chart: inout SparklineView!) -> NSView {
        let iconView = Symbol.iconView(name: icon, color: color, size: 13)
        let titleLabel = makeLabel(title, font: .systemFont(ofSize: 12.5, weight: .medium))
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.widthAnchor.constraint(equalToConstant: 56).isActive = true

        let valField = makeLabel(value, font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        let left = makeStack([iconView, titleLabel, valField],
                             orientation: .horizontal, alignment: .centerY, spacing: 6)

        let sparkline = SparklineView()
        sparkline.lineColor = color
        sparkline.showSpanBadge = false
        sparkline.setAccessibilityLabel("\(title) history")
        sparkline.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sparkline.widthAnchor.constraint(equalToConstant: 64),
            sparkline.heightAnchor.constraint(equalToConstant: 18),
        ])

        valueLabel = valField
        chart = sparkline

        return makeRow([left, NSView(), sparkline], width: width)
    }

    private func processColumn(title: String, rows: inout [ProcessRow]) -> NSStackView {
        let header = makeLabel(title, font: .systemFont(ofSize: 10, weight: .bold),
                               color: Theme.secondaryText)
        let column = makeStack([header], orientation: .vertical, alignment: .leading, spacing: 2.5)
        column.translatesAutoresizingMaskIntoConstraints = false

        rows = (0..<5).map { _ in
            let row = ProcessRow()
            let click = NSClickGestureRecognizer(target: self, action: #selector(activityMonitorClicked))
            row.view.addGestureRecognizer(click)
            return row
        }
        for row in rows {
            column.addArrangedSubview(row.view)
            row.view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return column
    }

    // MARK: Actions & Navigation

    @objc private func toggleProcessesClicked() {
        processesVisible.toggle()
        processDrawer.isHidden = !processesVisible
        listButton.isActive = processesVisible
        listButton.contentTintColor = processesVisible ? Theme.cpu : .labelColor
        onProcessesToggled?(processesVisible)
        onLayoutChanged?()
    }

    @objc private func backClicked() {
        showPage(.overview)
    }

    @objc private func activityMonitorClicked() {
        onOpenActivityMonitor?()
    }

    func showPage(_ page: DetailPage) {
        guard page != currentPage else { return }
        currentPage = page

        let isOverview = (page == .overview)
        overviewHeaderLeft.isHidden = !isOverview
        listButton.isHidden = !isOverview
        detailHeaderLeft.isHidden = isOverview
        detailTitleLabel.setText(page.title)

        overviewBody.isHidden = !isOverview
        detailContainer.isHidden = isOverview

        if !isOverview {
            for sub in detailContainer.arrangedSubviews {
                detailContainer.removeArrangedSubview(sub)
                sub.removeFromSuperview()
            }
            let detailView: NSView
            switch page {
            case .system:
                let v = systemDetailView ?? SystemDetailView(width: innerWidth)
                systemDetailView = v
                detailView = v
            case .network:
                let v = networkDetailView ?? NetworkDetailView(width: innerWidth)
                networkDetailView = v
                detailView = v
            case .disk:
                let v = diskDetailView ?? DiskDetailView(width: innerWidth)
                diskDetailView = v
                detailView = v
            case .power:
                let v = powerDetailView ?? PowerDetailView(width: innerWidth)
                powerDetailView = v
                detailView = v
            case .overview:
                return
            }
            detailContainer.addArrangedSubview(detailView)
        }

        if let snap = lastSnapshot {
            update(with: snap)
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        onPageChanged?(page)
        onLayoutChanged?()
    }

    // MARK: Update

    func update(with snapshot: MMMonitorSnapshot) {
        if !isViewLoaded { _ = view }
        lastSnapshot = snapshot
        let m = snapshot

        switch currentPage {
        case .system:
            systemDetailView?.update(with: m)
            return
        case .network:
            networkDetailView?.update(with: m)
            return
        case .disk:
            diskDetailView?.update(with: m)
            return
        case .power:
            powerDetailView?.update(with: m)
            return
        case .overview:
            break
        }

        // CPU (temperature = hotter P/E cluster hotspot, smoothed)
        let cpuText: String
        if !m.cpuAvailable {
            cpuText = "N/A"
        } else if let temp = m.cpuHotspotTempC {
            cpuText = format("%.0f%% · %.0f°C", m.cpuUsage, temp)
        } else {
            cpuText = format("%.0f%%", m.cpuUsage)
        }
        cpuValueLabel.setText(cpuText)
        cpuChart.update(values: m.cpuPoints)

        // GPU
        if m.gpuAvailable {
            gpuValueLabel.setText(m.gpuHotspot.available
                ? format("%.0f%% · %.0f°C", m.gpuUsage, m.gpuHotspot.celsius)
                : format("%.0f%%", m.gpuUsage))
            gpuValueLabel.setColor(.labelColor)
            if gpuChart.isHidden { gpuChart.isHidden = false }
            gpuChart.update(values: m.gpuPoints)
        } else {
            gpuValueLabel.setText("N/A")
            gpuValueLabel.setColor(Theme.secondaryText)
            if !gpuChart.isHidden { gpuChart.isHidden = true }
        }

        // Memory
        let pressure = m.memoryPressureText
        memValueLabel.setText(m.memoryAvailable
            ? format("%.1f / %.0f GB", m.memoryUsedGB, m.memoryTotalGB) : "N/A")
        memValueLabel.setColor(!m.memoryAvailable ? Theme.secondaryText
            : pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : .labelColor)
        memChart.update(values: m.memPoints)

        // Network
        netValueLabel.setText(m.networkAvailable
            ? "↓ \(formatRate(m.netInBps)) · ↑ \(formatRate(m.netOutBps))"
            : "Network N/A")
        var netParts: [String] = []
        if m.ethConnected {
            let spd = m.ethLinkSpeedBps > 0 ? " \(formatLinkSpeed(m.ethLinkSpeedBps))" : ""
            netParts.append("Eth\(spd)")
        }
        if m.wifiConnected {
            netParts.append("Wi-Fi \(m.wifiRSSI) dBm")
        }
        netSubLabel.setText(!m.networkIPAvailable
            ? "Network status unavailable"
            : netParts.isEmpty ? "Offline" : netParts.joined(separator: " · "))

        // Storage
        diskValueLabel.setText(m.diskAvailable ? format("%.0f GB free", m.diskFreeGB) : "Disk N/A")
        diskBar.progress = m.diskAvailable ? m.diskPercent / 100.0 : 0
        diskBar.fillColor = m.diskAvailable ? Theme.diskUsageColor(percent: m.diskPercent) : Theme.secondaryText

        // Power & Thermal
        // Label and thresholds must follow the source: SMC PSTR is whole
        // -system power, IOReport is SoC package; 18/28W are SoC-calibrated.
        let displayPowerW = m.hasSmcSystemPower ? m.smcSystemPowerW : m.systemPowerW
        let hasPower = m.hasSmcSystemPower || m.hasSystemPower
        let powerColor: NSColor = (!hasPower || m.hasSmcSystemPower) ? Theme.good
            : displayPowerW >= socPowerHotW ? Theme.hot
            : displayPowerW >= socPowerWarnW ? Theme.warn : Theme.good
        powerIcon.setTint(powerColor)

        if hasPower {
            powerValueLabel.setText(format(m.hasSmcSystemPower ? "System %.1fW" : "SoC %.1fW", displayPowerW))
        } else {
            powerValueLabel.setText("SoC --")
        }

        let thermal = Theme.thermalStatus()
        var subParts: [String] = []
        if m.hasFan { subParts.append(format("%.0f RPM", m.fanRPM)) }
        subParts.append(thermal.label)
        powerSubLabel.setText(subParts.joined(separator: " · "))
        powerSubLabel.setColor(thermal.label == "Normal" ? Theme.secondaryText : thermal.color)

        // Top processes drawer
        if processesVisible {
            updateRows(cpuRows, with: m.processesAvailable ? m.topCPUProcesses : []) { item in
                (format("%.1f%%", item.cpuPercent),
                 item.cpuPercent >= 50 ? Theme.hot : Theme.cpu)
            }
            updateRows(ramRows, with: m.processesAvailable ? m.topRAMProcesses : []) { item in
                (formatProcessMemory(item.memoryMB),
                 item.memoryMB >= 2048 ? Theme.hot : Theme.memory)
            }
        }
    }

    private func updateRows(_ rows: [ProcessRow],
                            with items: [MMProcessItem],
                            value: (MMProcessItem) -> (String, NSColor)) {
        for (index, row) in rows.enumerated() {
            guard index < items.count else {
                if !row.view.isHidden { row.view.isHidden = true }
                continue
            }
            let item = items[index]
            if row.view.isHidden { row.view.isHidden = false }
            row.nameLabel.setText(item.processName)
            let (text, color) = value(item)
            row.valueLabel.setText(text)
            row.valueLabel.setColor(color)
            row.view.dynamicToolTip = "\(item.processName) (PID \(item.pid)) · Click for Activity Monitor"
            row.view.setAccessibilityLabel("\(item.processName), \(text), opens Activity Monitor")
        }
    }
}

// MARK: - Interactive controls

/// Clickable wrapper for summary rows: subtle hover highlight and
/// pointing-hand cursor so each row reads as navigable to its detail page.
private final class ClickableSectionView: NSView {
    var onClick: (() -> Void)?
    private var hoverArea: NSTrackingArea?
    private var isHovering = false

    init(content: NSView, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        addGestureRecognizer(click)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleClick() {
        if isHovering {
            isHovering = false
            updateHoverBackground()
        }
        onClick?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isCursorInside() { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverBackground()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            DispatchQueue.main.async { [weak self] in self?.syncHoverWithCursor() }
        } else if isHovering {
            isHovering = false
            updateHoverBackground()
        }
    }

    private func isCursorInside() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point)
    }

    private func syncHoverWithCursor() {
        let hovering = isCursorInside()
        if hovering != isHovering {
            isHovering = hovering
            updateHoverBackground()
        }
        if hovering {
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isHovering { updateHoverBackground() }
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = 6
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovering
                ? NSColor.labelColor.withAlphaComponent(0.06).cgColor
                : NSColor.clear.cgColor
        }
    }
}

/// Borderless button with a subtle resting pill, hover highlight, and
/// pointing-hand cursor so header/footer actions read as clickable on first open.
final class HoverButton: NSButton {
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 3
    var isActive = false {
        didSet { if isActive != oldValue { updateHoverBackground() } }
    }

    private var hoverArea: NSTrackingArea?
    private var isHovering = false

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + horizontalPadding * 2,
                      height: base.height + verticalPadding * 2)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isCursorInside() { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverBackground()
    }

    // Reconcile hover state once onscreen and paint the resting pill immediately.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            updateHoverBackground()
            DispatchQueue.main.async { [weak self] in self?.syncHoverWithCursor() }
        } else if isHovering {
            isHovering = false
            updateHoverBackground()
        }
    }

    private func isCursorInside() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point)
    }

    private func syncHoverWithCursor() {
        let hovering = isCursorInside()
        if hovering != isHovering {
            isHovering = hovering
            updateHoverBackground()
        }
        if hovering {
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverBackground()
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = 6
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if isActive {
                color = Theme.cpu.withAlphaComponent(isHovering ? 0.24 : 0.16)
            } else {
                color = NSColor.labelColor.withAlphaComponent(isHovering ? 0.14 : 0.06)
            }
            layer?.backgroundColor = color.cgColor
        }
    }
}

/// Row view with hover highlight, pointing-hand cursor, and dynamic tooltip
/// so the click target is discoverable and 2s refreshes never cancel tooltips.
private final class ProcessRowView: NSView, NSViewToolTipOwner {
    var dynamicToolTip: String = ""
    private var hoverArea: NSTrackingArea?
    private var tipTag: NSView.ToolTipTag?
    private var lastTipBounds: NSRect = .zero
    private var isHovering = false

    override func layout() {
        super.layout()
        if bounds != lastTipBounds {
            if let tipTag { removeToolTip(tipTag) }
            lastTipBounds = bounds
            tipTag = bounds.isEmpty ? nil : addToolTip(bounds, owner: self, userData: nil)
        }
    }

    func view(_ view: NSView,
              stringForToolTip tag: NSView.ToolTipTag,
              point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        dynamicToolTip
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isCursorInside() { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverBackground()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            DispatchQueue.main.async { [weak self] in self?.syncHoverWithCursor() }
        } else if isHovering {
            isHovering = false
            updateHoverBackground()
        }
    }

    private func isCursorInside() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point)
    }

    private func syncHoverWithCursor() {
        let hovering = isCursorInside()
        if hovering != isHovering {
            isHovering = hovering
            updateHoverBackground()
        }
        if hovering {
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isHovering { updateHoverBackground() }
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = 4
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovering
                ? NSColor.labelColor.withAlphaComponent(0.08).cgColor
                : NSColor.clear.cgColor
        }
    }
}

private final class ProcessRow {
    let view = ProcessRowView()
    let nameLabel = makeLabel("", font: .systemFont(ofSize: 10.5))
    let valueLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10, weight: .semibold))
    let chevronLabel = makeLabel("›", font: .systemFont(ofSize: 11, weight: .semibold),
                                 color: .tertiaryLabelColor)

    init() {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel("Top process, opens Activity Monitor")

        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(rawValue: 1), for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        chevronLabel.translatesAutoresizingMaskIntoConstraints = false
        chevronLabel.setContentHuggingPriority(.required, for: .horizontal)

        view.addSubview(nameLabel)
        view.addSubview(valueLabel)
        view.addSubview(chevronLabel)
        NSLayoutConstraint.activate([
            view.heightAnchor.constraint(equalToConstant: 15),
            nameLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            nameLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: valueLabel.leadingAnchor, constant: -4),
            valueLabel.trailingAnchor.constraint(equalTo: chevronLabel.leadingAnchor, constant: -1),
            valueLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: 42),
            chevronLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -1),
            chevronLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
