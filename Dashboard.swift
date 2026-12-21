import AppKit

// MARK: - Compact dashboard

final class DashboardViewController: NSViewController {
    var onOpenActivityMonitor: (() -> Void)?
    var onProcessesToggled: ((Bool) -> Void)?
    var onPageChanged: ((DetailPage) -> Void)?
    var onLayoutChanged: (() -> Void)?

    private(set) var processesVisible = false
    private(set) var currentPage: DetailPage = .overview

    private let innerWidth: CGFloat = 286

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

    private var cpuValueLabel: NSTextField!
    private var cpuSubLabel: NSTextField!
    private var cpuChart: SparklineView!
    private var coreBars: CoreBarsView!
    private var cpuClusterLabel: NSTextField!

    private var gpuValueLabel: NSTextField!
    private var gpuSubLabel: NSTextField!
    private var gpuChart: SparklineView!

    private var memValueLabel: NSTextField!
    private var memSubLabel: NSTextField!
    private var memChart: SparklineView!
    private var memDetailLabel: NSTextField!
    private var memDetail2Label: NSTextField!

    private var netDownLabel: NSTextField!
    private var netUpLabel: NSTextField!
    private var netChart: SparklineView!

    private var ethRow: DynamicToolTipStack!
    private var ethIcon: NSImageView!
    private var ethTitleLabel: NSTextField!
    private var ethSpeedLabel: NSTextField!
    private var ethStatusLabel: NSTextField!
    private var ethIPLabel: NSTextField!
    private var ethIfaceLabel: NSTextField!
    private var lastEthSymbol = "cable.connector"

    private var wifiRow: DynamicToolTipStack!
    private var wifiIcon: NSImageView!
    private var wifiRssiLabel: NSTextField!
    private var wifiQualityLabel: NSTextField!
    private var wifiIPLabel: NSTextField!
    private var wifiSubRightLabel: NSTextField!

    private var diskFreeLabel: NSTextField!
    private var diskBar: PillBarView!
    private var diskUsedLabel: NSTextField!
    private var diskTotalLabel: NSTextField!

    // Mac mini M4 SoC package power thresholds (tune to your own idle/load measurements).
    private let socPowerWarnW: Double = 18.0
    private let socPowerHotW: Double = 28.0

    private var powerLeft: DynamicToolTipStack!
    private var powerIcon: NSImageView!
    private var powerValueLabel: NSTextField!
    private var powerSubLabel: NSTextField!
    private var thermalIcon: NSImageView!
    private var thermalLabel: NSTextField!
    private var thermalBox: NSStackView!

    private var processDrawer: NSStackView!
    private var cpuRows: [ProcessRow] = []
    private var ramRows: [ProcessRow] = []

    private var lastWifiSymbol = "wifi"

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
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: innerWidth + 32, height: 480))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .followsWindowActiveState

        let outer = makeStack([], orientation: .vertical, alignment: .leading, spacing: 5)
        outer.translatesAutoresizingMaskIntoConstraints = false

        // Header (Overview vs Detail with Back button)
        overviewHeaderLeft = makeStack(
            [Symbol.iconView(name: "waveform.path.ecg", color: .labelColor, size: 15),
             makeLabel("MiniMonitor", font: .systemFont(ofSize: 15, weight: .semibold))],
            orientation: .horizontal, alignment: .centerY, spacing: 7)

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

        // CPU / GPU / Memory / Network
        let cpuRow = sparklineSection(icon: "cpu", color: Theme.cpu, title: "CPU",
                                      value: "0%", sub: "System load", autoScale: false,
                                      valueLabel: &cpuValueLabel, subLabel: &cpuSubLabel, chart: &cpuChart)
        let gpuRow = sparklineSection(icon: "cube", color: Theme.gpu, title: "GPU",
                                      value: "0%", sub: "Device utilization", autoScale: false,
                                      valueLabel: &gpuValueLabel, subLabel: &gpuSubLabel, chart: &gpuChart)
        let memRow = sparklineSection(icon: "memorychip", color: Theme.memory, title: "Memory",
                                      value: "0.0 / 0 GB", sub: "Pressure · Normal", autoScale: false,
                                      valueLabel: &memValueLabel, subLabel: &memSubLabel, chart: &memChart)
        let netRow = networkSparklineSection(downLabel: &netDownLabel, upLabel: &netUpLabel, chart: &netChart)

        // Per-core bars (with E / P labels above clusters) + cluster averages
        coreBars = CoreBarsView()
        coreBars.setAccessibilityLabel("Per-core CPU utilization")
        coreBars.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            coreBars.widthAnchor.constraint(equalToConstant: 196),
            coreBars.heightAnchor.constraint(equalToConstant: 28),
        ])
        cpuClusterLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                                    color: Theme.secondaryText)
        cpuClusterLabel.alignment = .right
        let cpuDetailRow = makeRow([coreBars, NSView(), cpuClusterLabel], width: innerWidth)
        let cpuSection = makeStack([cpuRow, cpuDetailRow],
                                   orientation: .vertical, alignment: .leading, spacing: 3)
        cpuSection.translatesAutoresizingMaskIntoConstraints = false

        // Memory breakdown under the Memory row (compact for 768pt screens)
        memDetailLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                   color: Theme.secondaryText)
        memDetail2Label = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                    color: Theme.secondaryText)
        let memSection = makeStack([memRow, memDetailLabel, memDetail2Label],
                                   orientation: .vertical, alignment: .leading, spacing: 1)
        memSection.translatesAutoresizingMaskIntoConstraints = false

        // Connection rows: balanced 3-column grid (left 84pt, middle 88pt, right trailing)
        // so Ethernet and Wi-Fi align symmetrically across all three columns.
        let connLeftColWidth: CGFloat = 84
        let connMidColWidth: CGFloat = 88

        ethIcon = Symbol.iconView(name: "cable.connector", color: Theme.network, size: 13.5)
        ethTitleLabel = makeLabel("Ethernet", font: .systemFont(ofSize: 12.5, weight: .medium))
        let ethTitle: NSTextField = ethTitleLabel
        let ethLeft = makeStack([ethIcon, ethTitle],
                                orientation: .horizontal, alignment: .centerY, spacing: 6)
        ethLeft.translatesAutoresizingMaskIntoConstraints = false
        ethLeft.widthAnchor.constraint(equalToConstant: connLeftColWidth).isActive = true

        ethSpeedLabel = makeLabel("Connected", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        ethStatusLabel = makeLabel("Primary", font: .systemFont(ofSize: 10),
                                   color: Theme.secondaryText)
        let ethStats = makeStack([ethSpeedLabel, ethStatusLabel],
                                 orientation: .vertical, alignment: .leading, spacing: 1)
        ethStats.translatesAutoresizingMaskIntoConstraints = false
        ethStats.widthAnchor.constraint(equalToConstant: connMidColWidth).isActive = true

        ethIPLabel = makeLabel("-", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        ethIPLabel.alignment = .right
        ethIPLabel.lineBreakMode = .byTruncatingMiddle
        ethIfaceLabel = makeLabel("en0", font: .systemFont(ofSize: 10),
                                  color: Theme.secondaryText)
        ethIfaceLabel.alignment = .right
        let ethRight = makeStack([ethIPLabel, ethIfaceLabel],
                                 orientation: .vertical, alignment: .trailing, spacing: 1)
        ethRow = DynamicToolTipStack(views: [ethLeft, ethStats, NSView(), ethRight])
        ethRow.orientation = .horizontal
        ethRow.alignment = .centerY
        ethRow.spacing = 0
        ethRow.translatesAutoresizingMaskIntoConstraints = false
        ethRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        ethRow.isHidden = true

        // Wi-Fi (same 3-column grid as Ethernet)
        wifiIcon = Symbol.iconView(name: "wifi", color: Theme.wifi, size: 13.5)
        let wifiTitle = makeLabel("Wi-Fi", font: .systemFont(ofSize: 12.5, weight: .medium))
        let wifiLeft = makeStack([wifiIcon, wifiTitle],
                                 orientation: .horizontal, alignment: .centerY, spacing: 6)
        wifiLeft.translatesAutoresizingMaskIntoConstraints = false
        wifiLeft.widthAnchor.constraint(equalToConstant: connLeftColWidth).isActive = true

        wifiRssiLabel = makeLabel("-- dBm", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        wifiQualityLabel = makeLabel("Checking", font: .systemFont(ofSize: 10),
                                     color: Theme.secondaryText)
        let wifiStats = makeStack([wifiRssiLabel, wifiQualityLabel],
                                  orientation: .vertical, alignment: .leading, spacing: 1)
        wifiStats.translatesAutoresizingMaskIntoConstraints = false
        wifiStats.widthAnchor.constraint(equalToConstant: connMidColWidth).isActive = true

        wifiIPLabel = makeLabel("-", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        wifiIPLabel.alignment = .right
        wifiIPLabel.lineBreakMode = .byTruncatingMiddle
        wifiSubRightLabel = makeLabel("en1", font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                      color: Theme.secondaryText)
        wifiSubRightLabel.alignment = .right
        let wifiRight = makeStack([wifiIPLabel, wifiSubRightLabel],
                                  orientation: .vertical, alignment: .trailing, spacing: 1)
        wifiRow = DynamicToolTipStack(views: [wifiLeft, wifiStats, NSView(), wifiRight])
        wifiRow.orientation = .horizontal
        wifiRow.alignment = .centerY
        wifiRow.spacing = 0
        wifiRow.translatesAutoresizingMaskIntoConstraints = false
        wifiRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        let connectionSection = makeStack([ethRow, wifiRow],
                                          orientation: .vertical, alignment: .leading, spacing: 4)
        connectionSection.translatesAutoresizingMaskIntoConstraints = false

        // Storage
        let diskTitleRow = makeStack(
            [Symbol.iconView(name: "internaldrive", color: Theme.storage, size: 13),
             makeLabel("Storage", font: .systemFont(ofSize: 12.5, weight: .medium))],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        diskFreeLabel = makeLabel("0 GB free", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        diskFreeLabel.alignment = .right
        let diskTop = makeRow([diskTitleRow, NSView(), diskFreeLabel], width: innerWidth)

        diskBar = PillBarView()
        diskBar.fillColor = Theme.storage
        diskBar.setAccessibilityLabel("Storage usage")
        diskBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            diskBar.widthAnchor.constraint(equalToConstant: innerWidth),
            diskBar.heightAnchor.constraint(equalToConstant: 6),
        ])

        diskUsedLabel = makeLabel("0 GB used", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                                  color: Theme.secondaryText)
        diskTotalLabel = makeLabel("0 GB total", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                                   color: Theme.secondaryText)
        diskTotalLabel.alignment = .right
        let diskSub = makeRow([diskUsedLabel, NSView(), diskTotalLabel], width: innerWidth)

        let storageSection = makeStack([diskTop, diskBar, diskSub],
                                       orientation: .vertical, alignment: .leading, spacing: 3)
        storageSection.translatesAutoresizingMaskIntoConstraints = false

        // SoC Power & Thermal (Mac mini M4)
        powerIcon = Symbol.iconView(name: "bolt.fill", color: Theme.good, size: 12.5)
        powerValueLabel = makeLabel("SoC --W", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .bold))
        powerSubLabel = makeLabel("--°C", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
                                  color: Theme.secondaryText)
        powerLeft = DynamicToolTipStack(views: [powerIcon, powerValueLabel, powerSubLabel])
        powerLeft.orientation = .horizontal
        powerLeft.alignment = .centerY
        powerLeft.spacing = 5

        thermalIcon = Symbol.iconView(name: "thermometer.medium", color: Theme.good, size: 12.5)
        thermalLabel = makeLabel("Normal", font: .systemFont(ofSize: 11.5, weight: .regular),
                                 color: Theme.secondaryText)
        thermalBox = makeStack([thermalIcon, thermalLabel],
                               orientation: .horizontal, alignment: .centerY, spacing: 4)

        let powerRow = makeRow([powerLeft, NSView(), thermalBox], width: innerWidth)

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

        let clickCpu = ClickableSectionView(content: cpuSection) { [weak self] in self?.showPage(.system) }
        let clickGpu = ClickableSectionView(content: gpuRow) { [weak self] in self?.showPage(.system) }
        let clickMem = ClickableSectionView(content: memSection) { [weak self] in self?.showPage(.system) }
        let clickNet = ClickableSectionView(content: netRow) { [weak self] in self?.showPage(.network) }
        let clickConn = ClickableSectionView(content: connectionSection) { [weak self] in self?.showPage(.network) }
        let clickDisk = ClickableSectionView(content: storageSection) { [weak self] in self?.showPage(.disk) }
        let clickPower = ClickableSectionView(content: powerRow) { [weak self] in self?.showPage(.power) }

        overviewBody = makeStack(
            [clickCpu, makeDivider(), clickGpu, makeDivider(), clickMem, makeDivider(),
             clickNet, makeDivider(), clickConn, makeDivider(), clickDisk, makeDivider(),
             clickPower, processDrawer],
            orientation: .vertical, alignment: .leading, spacing: 5)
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

    private func sparklineSection(icon: String, color: NSColor, title: String,
                                  value: String, sub: String, autoScale: Bool,
                                  valueLabel: inout NSTextField!,
                                  subLabel: inout NSTextField!,
                                  chart: inout SparklineView!) -> NSView {
        let titleRow = makeStack(
            [Symbol.iconView(name: icon, color: color, size: 13),
             makeLabel(title, font: .systemFont(ofSize: 12.5, weight: .medium))],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let valueField = makeLabel(value, font: .monospacedDigitSystemFont(ofSize: 18, weight: .bold))
        let subField = makeLabel(sub, font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        let leftColumn = makeStack([titleRow, valueField, subField],
                                   orientation: .vertical, alignment: .leading, spacing: 1.5)
        leftColumn.translatesAutoresizingMaskIntoConstraints = false

        let sparkline = SparklineView()
        sparkline.lineColor = color
        sparkline.autoScale = autoScale
        sparkline.setAccessibilityLabel("\(title) history")
        sparkline.translatesAutoresizingMaskIntoConstraints = false

        valueLabel = valueField
        subLabel = subField
        chart = sparkline

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(leftColumn)
        row.addSubview(sparkline)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerWidth),
            leftColumn.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leftColumn.topAnchor.constraint(equalTo: row.topAnchor),
            leftColumn.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            sparkline.widthAnchor.constraint(equalToConstant: 136),
            sparkline.heightAnchor.constraint(equalToConstant: 36),
            sparkline.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            sparkline.centerYAnchor.constraint(equalTo: valueField.centerYAnchor),
        ])
        return row
    }

    /// Network section with equal visual weight for download (↓) and upload (↑).
    private func networkSparklineSection(downLabel: inout NSTextField!,
                                         upLabel: inout NSTextField!,
                                         chart: inout SparklineView!) -> NSView {
        let titleRow = makeStack(
            [Symbol.iconView(name: "globe", color: Theme.network, size: 13),
             makeLabel("Network", font: .systemFont(ofSize: 12.5, weight: .medium))],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let downField = makeLabel("↓ 0 B/s", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        let upField = makeLabel("↑ 0 B/s", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        let ratesStack = makeStack([downField, upField],
                                   orientation: .vertical, alignment: .leading, spacing: 1)
        let leftColumn = makeStack([titleRow, ratesStack],
                                   orientation: .vertical, alignment: .leading, spacing: 2)
        leftColumn.translatesAutoresizingMaskIntoConstraints = false

        let sparkline = SparklineView()
        sparkline.lineColor = Theme.network
        sparkline.autoScale = true
        sparkline.setAccessibilityLabel("Network history")
        sparkline.translatesAutoresizingMaskIntoConstraints = false

        downLabel = downField
        upLabel = upField
        chart = sparkline

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(leftColumn)
        row.addSubview(sparkline)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: innerWidth),
            leftColumn.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leftColumn.topAnchor.constraint(equalTo: row.topAnchor),
            leftColumn.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            sparkline.widthAnchor.constraint(equalToConstant: 136),
            sparkline.heightAnchor.constraint(equalToConstant: 36),
            sparkline.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            sparkline.centerYAnchor.constraint(equalTo: ratesStack.centerYAnchor),
        ])
        return row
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

        // CPU
        cpuValueLabel.setText(format("%.0f%%", m.cpuUsage))
        cpuSubLabel.setText("System load · \(m.coreCount)C")
        cpuChart.update(values: m.cpuPoints)
        let corePoints = m.cpuCorePoints
        coreBars.update(values: corePoints)
        if corePoints.count >= 10 {
            let effAvg = corePoints.prefix(6).reduce(0, +) / 6.0
            let perfAvg = corePoints.dropFirst(6).prefix(4).reduce(0, +) / 4.0
            cpuClusterLabel.setText(format("E %.0f%% · P %.0f%%", effAvg, perfAvg))
        } else {
            cpuClusterLabel.setText("\(m.coreCount) cores")
        }

        // GPU
        if m.gpuAvailable {
            gpuValueLabel.setText(format("%.0f%%", m.gpuUsage))
            gpuValueLabel.setColor(.labelColor)
            gpuSubLabel.setText(m.gpuCoreCount > 0
                ? "Device utilization · \(m.gpuCoreCount)C"
                : "Device utilization")
            if gpuChart.isHidden { gpuChart.isHidden = false }
            gpuChart.update(values: m.gpuPoints)
        } else {
            gpuValueLabel.setText("N/A")
            gpuValueLabel.setColor(Theme.secondaryText)
            gpuSubLabel.setText("Unavailable")
            if !gpuChart.isHidden { gpuChart.isHidden = true }
        }

        // Memory
        memValueLabel.setText(format("%.1f / %.0f GB", m.memoryUsedGB, m.memoryTotalGB))
        let pressure = m.memoryPressureText
        memSubLabel.setText("Pressure · \(pressure)")
        memSubLabel.setColor(pressure == "Critical" ? Theme.hot
                             : pressure == "Warning" ? Theme.warn
                             : Theme.secondaryText)
        memChart.update(values: m.memPoints)
        memDetailLabel.setText(format("App %.1f · Wired %.1f · Compressed %.1f GB",
                                      m.memAppGB, m.memWiredGB, m.memCompressedGB))
        if m.swapTotalGB > 0 {
            memDetail2Label.setText(format("Cache %.1f · Free %.1f · Swap %.1f/%.1f GB",
                                           m.memCachedGB, m.memFreeGB,
                                           m.swapUsedGB, m.swapTotalGB))
        } else {
            memDetail2Label.setText(format("Cache %.1f · Free %.1f · Swap 0 GB",
                                           m.memCachedGB, m.memFreeGB))
        }

        // Network (tag active interface when Ethernet & Wi-Fi are both up)
        netDownLabel.setText("↓ \(formatRate(m.netInBps))")
        var netUpText = "↑ \(formatRate(m.netOutBps))"
        if m.ethConnected && m.wifiConnected {
            let ethTotal = m.ethInBps + m.ethOutBps
            let wifiTotal = m.wifiInBps + m.wifiOutBps
            if ethTotal >= 1024 && ethTotal >= wifiTotal * 2 {
                netUpText += " · Eth"
            } else if wifiTotal >= 1024 && wifiTotal >= ethTotal * 2 {
                netUpText += " · Wi-Fi"
            }
        }
        netUpLabel.setText(netUpText)
        netChart.update(values: m.netPoints)

        // Ethernet / wired / primary non-Wi-Fi connection row (no graph; inline IP + interface on right).
        let primaryType = m.netInterfaceType
        let hasPrimaryIP = m.netIPAddressText != "-"
        let showWiredPrimary = hasPrimaryIP
            && (primaryType == MMNetInterfaceCellular || primaryType == MMNetInterfaceOther)
        let showEth = m.ethConnected || showWiredPrimary
        let prevEthHidden = ethRow.isHidden
        if showEth {
            let useOtherPrimary = showWiredPrimary
            let isEthernet = !useOtherPrimary
            let symbol = isEthernet ? "cable.connector"
                : primaryType == MMNetInterfaceCellular ? "antenna.radiowaves.left.and.right" : "network"
            if symbol != lastEthSymbol {
                lastEthSymbol = symbol
                ethIcon.image = Symbol.image(name: symbol, size: 13.5, weight: .medium)
            }
            ethTitleLabel.setText(isEthernet ? "Ethernet"
                                  : primaryType == MMNetInterfaceCellular ? "Cellular" : "Network")
            let iface = isEthernet ? m.ethInterfaceName : m.netInterfaceName
            let ip = isEthernet ? m.ethIPAddressText : m.netIPAddressText
            let speed = isEthernet ? m.ethLinkSpeedBps : m.netLinkSpeedBps
            ethSpeedLabel.setText(speed > 0 ? formatLinkSpeed(speed) : "Connected")
            let isPrimary = (isEthernet && primaryType == MMNetInterfaceEthernet) || useOtherPrimary
            ethStatusLabel.setText(isPrimary && (m.wifiConnected || (useOtherPrimary && m.ethConnected))
                                   ? "Primary" : "Connected")
            ethIPLabel.setText(ip)
            ethIfaceLabel.setText(iface)
            if isEthernet {
                ethRow.dynamicToolTip = "↓ \(formatRate(m.ethInBps)) · ↑ \(formatRate(m.ethOutBps))"
            } else if m.ethConnected {
                ethRow.dynamicToolTip = "Ethernet \(m.ethInterfaceName) · \(m.ethIPAddressText) · ↓ \(formatRate(m.ethInBps)) · ↑ \(formatRate(m.ethOutBps))"
            } else {
                ethRow.dynamicToolTip = ""
            }
        }
        if prevEthHidden != !showEth {
            ethRow.isHidden = !showEth
        }

        // Wi-Fi row (shown whenever Wi-Fi is on/connected, or as fallback when wired is absent).
        let showWifi = !showEth || m.wifiPowerOn || m.wifiConnected
        let prevWifiHidden = wifiRow.isHidden
        if showWifi {
            let wifiColor: NSColor = (!m.wifiPowerOn || !m.wifiConnected)
                ? Theme.secondaryText
                : (m.wifiRSSI < -75 ? Theme.hot : (m.wifiRSSI < -65 ? Theme.warn : Theme.wifi))
            let wifiSymbol = m.wifiConnected ? "wifi" : "wifi.slash"
            if wifiSymbol != lastWifiSymbol {
                lastWifiSymbol = wifiSymbol
                wifiIcon.image = Symbol.image(name: wifiSymbol, size: 13.5, weight: .medium)
            }
            wifiIcon.setTint(wifiColor)
            wifiRssiLabel.setText(m.wifiConnected ? "\(m.wifiRSSI) dBm" : "-- dBm")
            let qual = (m.wifiConnected && primaryType == MMNetInterfaceWiFi && showEth)
                ? "\(m.wifiQualityText) · Primary"
                : m.wifiQualityText
            wifiQualityLabel.setText(qual)

            if m.wifiConnected {
                wifiIPLabel.setText(m.wifiIPAddressText)
                let rightSub = m.wifiTxRateMbps > 0
                    ? "\(m.wifiInterfaceName) · \(format("%.0f", m.wifiTxRateMbps)) Mbps"
                    : m.wifiInterfaceName
                wifiSubRightLabel.setText(rightSub)
                wifiRow.dynamicToolTip = "Noise \(m.wifiNoise) dBm · ↓ \(formatRate(m.wifiInBps)) · ↑ \(formatRate(m.wifiOutBps))"
            } else {
                wifiIPLabel.setText("-")
                wifiSubRightLabel.setText(m.wifiPowerOn ? "Not connected" : "Off")
                wifiRow.dynamicToolTip = ""
            }
        }
        if prevWifiHidden != !showWifi {
            wifiRow.isHidden = !showWifi
        }
        if prevEthHidden != ethRow.isHidden || prevWifiHidden != wifiRow.isHidden {
            onLayoutChanged?()
        }

        // Storage
        diskFreeLabel.setText(format("%.0f GB free", m.diskFreeGB))
        diskBar.progress = m.diskPercent / 100
        diskBar.fillColor = m.diskPercent >= 90 ? Theme.hot
            : m.diskPercent >= 75 ? Theme.warn : Theme.storage
        diskUsedLabel.setText(format("%.0f GB used", m.diskUsedGB))
        diskTotalLabel.setText(format("%.0f GB total", m.diskTotalGB))

        // Mac mini M4 SoC Power + Temp + Fan
        let powerColor: NSColor = !m.hasSystemPower ? Theme.good
            : m.systemPowerW >= socPowerHotW ? Theme.hot
            : m.systemPowerW >= socPowerWarnW ? Theme.warn
            : Theme.good
        powerIcon.setTint(powerColor)
        let fanSuffix = m.hasFan ? format(" · %.0f RPM", m.fanRPM) : ""
        if m.hasSystemPower {
            powerValueLabel.setText(format("SoC %.1fW", m.systemPowerW))
            let sub = m.hasCpuTemp
                ? format("%.0f°C", m.cpuTempC) + fanSuffix
                : (m.hasFan ? format("%.0f RPM", m.fanRPM) : "Package")
            powerSubLabel.setText(sub)
        } else if m.hasCpuTemp {
            powerValueLabel.setText(format("SoC %.0f°C", m.cpuTempC))
            powerSubLabel.setText(m.hasFan ? format("%.0f RPM", m.fanRPM) : "Temp")
        } else {
            powerValueLabel.setText("SoC --")
            powerSubLabel.setText(m.hasFan ? format("%.0f RPM", m.fanRPM) : "Unavailable")
        }

        var powerTooltipParts: [String] = []
        if m.hasSystemPower, m.cpuPowerW + m.gpuPowerW + m.anePowerW + m.dramPowerW > 0 {
            powerTooltipParts.append(format("CPU %.1fW · GPU %.1fW · ANE %.1fW · DRAM %.1fW",
                                            m.cpuPowerW, m.gpuPowerW, m.anePowerW, m.dramPowerW))
        } else if m.hasCpuTemp, m.hasSystemPower {
            powerTooltipParts.append(format("SoC %.0f°C · %.1fW", m.cpuTempC, m.systemPowerW))
        } else if m.hasCpuTemp {
            powerTooltipParts.append(format("SoC %.0f°C", m.cpuTempC))
        }
        if m.hasFan {
            if m.fanMaxRPM > 0 {
                powerTooltipParts.append(format("Fan %.0f / %.0f RPM", m.fanRPM, m.fanMaxRPM))
            } else {
                powerTooltipParts.append(format("Fan %.0f RPM", m.fanRPM))
            }
        }
        powerLeft.dynamicToolTip = powerTooltipParts.joined(separator: "\n")

        // Thermal state
        let (thermalText, thermalColor): (String, NSColor)
        switch ProcessInfo.processInfo.thermalState {
        case .fair: (thermalText, thermalColor) = ("Fair", Theme.warn)
        case .serious: (thermalText, thermalColor) = ("Serious", Theme.warn)
        case .critical: (thermalText, thermalColor) = ("Critical", Theme.hot)
        default: (thermalText, thermalColor) = ("Normal", Theme.good)
        }
        thermalIcon.setTint(thermalColor)
        thermalLabel.setText(thermalText)
        thermalLabel.setColor(thermalText == "Normal" ? Theme.secondaryText : thermalColor)
        thermalBox.setToolTipText("macOS thermal pressure: \(thermalText)")

        // Top processes drawer
        if processesVisible {
            updateRows(cpuRows, with: m.topCPUProcesses) { item in
                (format("%.1f%%", item.cpuPercent),
                 item.cpuPercent >= 50 ? Theme.hot : Theme.cpu)
            }
            updateRows(ramRows, with: m.topRAMProcesses) { item in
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

// MARK: - One top-process row

/// Clickable wrapper for summary sections: subtle hover highlight and
/// pointing-hand cursor so each section reads as navigable to its detail page.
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
            content.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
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
        onClick?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isHovering { updateHoverBackground() }
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = 6
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovering
                ? NSColor.labelColor.withAlphaComponent(0.05).cgColor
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

/// Stack view whose tooltip text updates dynamically via NSViewToolTipOwner
/// without mutating `view.toolTip` (which resets AppKit's hover timer on every 2s tick).
private final class DynamicToolTipStack: NSStackView, NSViewToolTipOwner {
    var dynamicToolTip: String = ""
    private var tipTag: NSView.ToolTipTag?
    private var lastTipBounds: NSRect = .zero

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
