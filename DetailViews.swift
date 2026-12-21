import AppKit

// MARK: - Detail page navigation

enum DetailPage: Equatable {
    case overview
    case system
    case network
    case disk
    case power

    var title: String {
        switch self {
        case .overview: return "MiniMonitor"
        case .system:   return "System"
        case .network:  return "Network"
        case .disk:     return "Disk"
        case .power:    return "Power"
        }
    }
}

// MARK: - Shared detail card & key-value builders

private final class CardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        updateColors()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.cornerRadius = 8
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        }
    }
}

private final class BadgePillView: NSView {
    let label: NSTextField
    var pillColor: NSColor = NSColor.labelColor.withAlphaComponent(0.10) {
        didSet { updateColors() }
    }

    init(text: String, fontSize: CGFloat = 9.5, textColor: NSColor = Theme.secondaryText) {
        label = makeLabel(text, font: .systemFont(ofSize: fontSize, weight: .medium), color: textColor)
        label.translatesAutoresizingMaskIntoConstraints = false
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = pillColor.cgColor
        }
    }
}

private func makeDetailDivider(width: CGFloat) -> HairlineView {
    let line = HairlineView()
    line.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        line.widthAnchor.constraint(equalToConstant: width),
        line.heightAnchor.constraint(equalToConstant: 1),
    ])
    return line
}

private func makeKeyValueRow(key: String, value: String, width: CGFloat) -> (NSStackView, NSTextField) {
    let keyLabel = makeLabel(key, font: .systemFont(ofSize: 11.5), color: Theme.secondaryText)
    let valLabel = makeLabel(value, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
    valLabel.alignment = .right
    let row = makeRow([keyLabel, NSView(), valLabel], width: width)
    return (row, valLabel)
}

private func makeTempCard(icon: String, title: String, width: CGFloat) -> (CardView, NSTextField) {
    let card = CardView()
    card.translatesAutoresizingMaskIntoConstraints = false
    let header = makeStack(
        [Symbol.iconView(name: icon, color: Theme.secondaryText, size: 11.5),
         makeLabel(title, font: .systemFont(ofSize: 11, weight: .medium), color: Theme.secondaryText)],
        orientation: .horizontal, alignment: .centerY, spacing: 4)
    let valueLabel = makeLabel("-- °C", font: .monospacedDigitSystemFont(ofSize: 17, weight: .bold))
    let stack = makeStack([header, valueLabel], orientation: .vertical, alignment: .centerX, spacing: 3)
    stack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(stack)
    NSLayoutConstraint.activate([
        card.widthAnchor.constraint(equalToConstant: width),
        stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
        stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        stack.centerXAnchor.constraint(equalTo: card.centerXAnchor),
    ])
    return (card, valueLabel)
}

// MARK: - 1. System detail view (CPU/GPU temps, charts, Memory breakdown, Uptime)

final class SystemDetailView: NSView {
    private let cpuTempLabel: NSTextField
    private let gpuTempLabel: NSTextField
    private let cpuBar: PillBarView
    private let cpuPctLabel: NSTextField
    private let cpuChart: SparklineView
    private let coreBars: CoreBarsView
    private let cpuClusterLabel: NSTextField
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
        let cardWidth = floor((width - 8) / 2)
        let (cpuCard, cpuTemp) = makeTempCard(icon: "cpu", title: "CPU", width: cardWidth)
        let (gpuCard, gpuTemp) = makeTempCard(icon: "cube", title: "GPU", width: cardWidth)
        cpuTempLabel = cpuTemp
        gpuTempLabel = gpuTemp

        cpuBar = PillBarView()
        cpuBar.fillColor = Theme.cpu
        cpuPctLabel = makeLabel("0%", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        cpuPctLabel.alignment = .right
        cpuChart = SparklineView()
        cpuChart.lineColor = Theme.cpu
        coreBars = CoreBarsView()
        coreBars.setAccessibilityLabel("Per-core CPU utilization")
        cpuClusterLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                    color: Theme.secondaryText)
        cpuClusterLabel.alignment = .right

        gpuBar = PillBarView()
        gpuBar.fillColor = Theme.gpu
        gpuPctLabel = makeLabel("0%", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        gpuPctLabel.alignment = .right
        gpuChart = SparklineView()
        gpuChart.lineColor = Theme.gpu

        pressureBadge = BadgePillView(text: "● Normal", fontSize: 10, textColor: Theme.good)
        memTotalLabel = makeLabel("0.0 / 16 GB", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        memTotalLabel.alignment = .right

        let (appRow, appLbl) = makeKeyValueRow(key: "App", value: "0.0 GB", width: width)
        let (wiredRow, wiredLbl) = makeKeyValueRow(key: "Wired", value: "0.0 GB", width: width)
        let (compRow, compLbl) = makeKeyValueRow(key: "Compressed", value: "0.0 GB", width: width)
        let (cacheRow, cacheLbl) = makeKeyValueRow(key: "Cached files", value: "0.0 GB", width: width)
        let (swapRow, swapLbl) = makeKeyValueRow(key: "Swap used", value: "0 GB", width: width)
        memAppLabel = appLbl
        memWiredLabel = wiredLbl
        memCompLabel = compLbl
        memCacheLabel = cacheLbl
        memSwapLabel = swapLbl

        memChart = SparklineView()
        memChart.lineColor = Theme.memory

        uptimeLabel = makeLabel("Up for --", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                                color: Theme.secondaryText)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let tempTitle = makeLabel("Temperatures", font: .systemFont(ofSize: 11, weight: .semibold),
                                  color: Theme.secondaryText)
        let tempRow = makeStack([cpuCard, gpuCard], orientation: .horizontal, alignment: .centerY, spacing: 8)

        let usageTitle = makeLabel("Hardware usage", font: .systemFont(ofSize: 11, weight: .semibold),
                                   color: Theme.secondaryText)

        let cpuLabel = makeLabel("CPU", font: .systemFont(ofSize: 12, weight: .medium))
        cpuLabel.translatesAutoresizingMaskIntoConstraints = false
        cpuLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true
        cpuBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cpuBar.widthAnchor.constraint(equalToConstant: width - 86),
            cpuBar.heightAnchor.constraint(equalToConstant: 6),
        ])
        let cpuBarRow = makeRow([cpuLabel, cpuBar, NSView(), cpuPctLabel], width: width, spacing: 6)

        cpuChart.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cpuChart.widthAnchor.constraint(equalToConstant: width),
            cpuChart.heightAnchor.constraint(equalToConstant: 36),
        ])

        coreBars.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            coreBars.widthAnchor.constraint(equalToConstant: 196),
            coreBars.heightAnchor.constraint(equalToConstant: 26),
        ])
        let coreRow = makeRow([coreBars, NSView(), cpuClusterLabel], width: width)

        let gpuLabel = makeLabel("GPU", font: .systemFont(ofSize: 12, weight: .medium))
        gpuLabel.translatesAutoresizingMaskIntoConstraints = false
        gpuLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true
        gpuBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            gpuBar.widthAnchor.constraint(equalToConstant: width - 86),
            gpuBar.heightAnchor.constraint(equalToConstant: 6),
        ])
        let gpuBarRow = makeRow([gpuLabel, gpuBar, NSView(), gpuPctLabel], width: width, spacing: 6)

        gpuChart.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            gpuChart.widthAnchor.constraint(equalToConstant: width),
            gpuChart.heightAnchor.constraint(equalToConstant: 36),
        ])

        let memTitle = makeLabel("Memory", font: .systemFont(ofSize: 11, weight: .semibold),
                                 color: Theme.secondaryText)
        let memPressureLeft = makeStack(
            [makeLabel("Pressure", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText),
             pressureBadge],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let memTopRow = makeRow([memPressureLeft, NSView(), memTotalLabel], width: width)

        memChart.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            memChart.widthAnchor.constraint(equalToConstant: width),
            memChart.heightAnchor.constraint(equalToConstant: 34),
        ])

        let uptimeRow = makeStack(
            [Symbol.iconView(name: "clock", color: Theme.secondaryText, size: 12), uptimeLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let stack = makeStack(
            [tempTitle, tempRow, makeDetailDivider(width: width),
             usageTitle, cpuBarRow, cpuChart, coreRow, gpuBarRow, gpuChart, makeDetailDivider(width: width),
             memTitle, memTopRow, appRow, wiredRow, compRow, cacheRow, swapRow, memChart,
             makeDetailDivider(width: width), uptimeRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        cpuTempLabel.setText(m.hasCpuTemp ? format("%.0f °C", m.cpuTempC) : "-- °C")
        if m.hasGpuTemp {
            gpuTempLabel.setText(format("%.0f °C", m.gpuTempC))
        } else if m.hasCpuTemp {
            gpuTempLabel.setText(format("%.0f °C", m.cpuTempC))
        } else {
            gpuTempLabel.setText("-- °C")
        }

        cpuBar.progress = m.cpuUsage / 100.0
        cpuPctLabel.setText(format("%.0f%%", m.cpuUsage))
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

        gpuBar.progress = m.gpuAvailable ? m.gpuUsage / 100.0 : 0
        gpuPctLabel.setText(m.gpuAvailable ? format("%.0f%%", m.gpuUsage) : "N/A")
        gpuChart.update(values: m.gpuPoints)

        let pressure = m.memoryPressureText
        let pColor: NSColor = pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : Theme.good
        pressureBadge.label.setText("● \(pressure)")
        pressureBadge.label.setColor(pColor)
        pressureBadge.pillColor = pColor.withAlphaComponent(0.16)

        memTotalLabel.setText(format("%.2f / %.0f GB", m.memoryUsedGB, m.memoryTotalGB))
        memAppLabel.setText(format("%.2f GB", m.memAppGB))
        memWiredLabel.setText(format("%.2f GB", m.memWiredGB))
        memCompLabel.setText(m.memCompressedGB < 1.0
                             ? format("%.0f MB", m.memCompressedGB * 1024.0)
                             : format("%.2f GB", m.memCompressedGB))
        memCacheLabel.setText(format("%.2f GB", m.memCachedGB))
        memSwapLabel.setText(m.swapUsedGB > 0.001
                             ? format("%.2f / %.1f GB", m.swapUsedGB, m.swapTotalGB)
                             : "Zero KB")
        memChart.update(values: m.memPoints)
        uptimeLabel.setText("Up for \(formatUptime(ProcessInfo.processInfo.systemUptime))")
    }
}

// MARK: - 2. Network detail view (Dual ↓/↑ chart, session totals, IPs, Speed test)

final class NetworkDetailView: NSView {
    private let downValueLabel: NSTextField
    private let upValueLabel: NSTextField
    private let dualChart: DualSparklineView
    private let sessionLabel: NSTextField
    private let ipEthLabel: NSTextField
    private let ipWifiLabel: NSTextField
    private let speedButton: HoverButton
    private let speedResultLabel: NSTextField

    private var speedProcess: Process?

    init(width: CGFloat) {
        downValueLabel = makeLabel("0 B/s", font: .monospacedDigitSystemFont(ofSize: 15, weight: .bold))
        upValueLabel = makeLabel("0 B/s", font: .monospacedDigitSystemFont(ofSize: 15, weight: .bold))

        dualChart = DualSparklineView()
        dualChart.primaryColor = Theme.cpu
        dualChart.secondaryColor = Theme.good
        dualChart.autoScaleFloor = 20_480.0

        let (sessionRow, sessLbl) = makeKeyValueRow(key: "This session", value: "↓ 0 B  ↑ 0 B", width: width)
        sessionLabel = sessLbl

        ipEthLabel = makeLabel("-", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        ipEthLabel.alignment = .right
        ipWifiLabel = makeLabel("-", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        ipWifiLabel.alignment = .right

        speedButton = HoverButton(
            title: " Speed test",
            image: Symbol.image(name: "gauge.with.dots.needle.67percent", size: 12, weight: .medium) ?? NSImage(),
            target: nil,
            action: nil)
        speedButton.isBordered = false
        speedButton.imagePosition = .imageLeading
        speedButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        speedButton.contentTintColor = .labelColor
        speedButton.horizontalPadding = 8
        speedButton.verticalPadding = 4
        speedButton.toolTip = "Run macOS built-in networkQuality speed test"

        speedResultLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                                     color: Theme.secondaryText)
        speedResultLabel.alignment = .right

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        speedButton.target = self
        speedButton.action = #selector(toggleSpeedTest)

        let downCol = makeStack(
            [Symbol.iconView(name: "arrow.down", color: Theme.cpu, size: 12),
             makeStack([downValueLabel,
                        makeLabel("Download", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let upCol = makeStack(
            [Symbol.iconView(name: "arrow.up", color: Theme.good, size: 12),
             makeStack([upValueLabel,
                        makeLabel("Upload", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let ratesRow = makeStack([downCol, upCol], orientation: .horizontal, alignment: .centerY, spacing: 12)
        ratesRow.distribution = .fillEqually
        ratesRow.translatesAutoresizingMaskIntoConstraints = false
        ratesRow.widthAnchor.constraint(equalToConstant: width).isActive = true

        dualChart.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dualChart.widthAnchor.constraint(equalToConstant: width),
            dualChart.heightAnchor.constraint(equalToConstant: 64),
        ])

        let ipTitle = makeLabel("Local IPv4", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText)
        let ipRight = makeStack([ipEthLabel, ipWifiLabel], orientation: .vertical, alignment: .trailing, spacing: 2)
        let ipRow = makeRow([ipTitle, NSView(), ipRight], width: width)
        ipRow.alignment = .top

        let speedRow = makeRow([speedButton, NSView(), speedResultLabel], width: width)

        let stack = makeStack(
            [ratesRow, dualChart, makeDetailDivider(width: width),
             sessionRow, makeDetailDivider(width: width),
             ipRow, makeDetailDivider(width: width),
             speedRow],
            orientation: .vertical, alignment: .leading, spacing: 7)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let proc = speedProcess, proc.isRunning {
            proc.terminate()
        }
    }

    func update(with m: MMMonitorSnapshot) {
        downValueLabel.setText(formatRate(m.netInBps))
        upValueLabel.setText(formatRate(m.netOutBps))
        dualChart.update(primary: m.netInPoints, secondary: m.netOutPoints)
        sessionLabel.setText("↓ \(formatBytes(m.netSessionInBytes))   ↑ \(formatBytes(m.netSessionOutBytes))")

        if m.ethConnected {
            let speed = m.ethLinkSpeedBps > 0 ? " · \(formatLinkSpeed(m.ethLinkSpeedBps))" : ""
            ipEthLabel.setText("\(m.ethIPAddressText) (Ethernet\(speed))")
            if ipEthLabel.isHidden { ipEthLabel.isHidden = false }
        } else {
            if !ipEthLabel.isHidden { ipEthLabel.isHidden = true }
        }
        if m.wifiConnected {
            ipWifiLabel.setText("\(m.wifiIPAddressText) (Wi-Fi · \(m.wifiRSSI) dBm)")
            if ipWifiLabel.isHidden { ipWifiLabel.isHidden = false }
        } else if !m.ethConnected {
            ipWifiLabel.setText("Offline")
            if ipWifiLabel.isHidden { ipWifiLabel.isHidden = false }
        } else {
            if !ipWifiLabel.isHidden { ipWifiLabel.isHidden = true }
        }
    }

    @objc private func toggleSpeedTest() {
        if let proc = speedProcess, proc.isRunning {
            proc.terminate()
            speedProcess = nil
            speedButton.title = " Speed test"
            speedButton.isActive = false
            speedResultLabel.setText("Cancelled")
            return
        }

        speedButton.title = " Running…"
        speedButton.isActive = true
        speedResultLabel.setText("Testing…")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
        proc.arguments = ["-c"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        speedProcess = proc

        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let resultText = Self.parseNetworkQuality(data)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.speedProcess = nil
                    self.speedButton.title = " Speed test"
                    self.speedButton.isActive = false
                    self.speedResultLabel.setText(resultText)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.speedProcess = nil
                    self.speedButton.title = " Speed test"
                    self.speedButton.isActive = false
                    self.speedResultLabel.setText("Unavailable")
                }
            }
        }
    }

    private static func parseNetworkQuality(_ data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Failed"
        }
        let dlBps = (json["dl_throughput"] as? Double) ?? 0
        let ulBps = (json["ul_throughput"] as? Double) ?? 0
        guard dlBps > 0 || ulBps > 0 else { return "Failed" }
        let dlMbps = dlBps / 1_000_000.0
        let ulMbps = ulBps / 1_000_000.0
        return format("↓ %.0f · ↑ %.0f Mbps", dlMbps, ulMbps)
    }
}

// MARK: - 3. Disk detail view (Usage + purgeable, Live I/O + session, NVMe SMART)

final class DiskDetailView: NSView {
    private let volumeNameLabel: NSTextField
    private let usageBar: PillBarView
    private let usedPctLabel: NSTextField
    private let availLabel: NSTextField
    private let usedTotalLabel: NSTextField
    private let purgeableLabel: NSTextField

    private let readRateLabel: NSTextField
    private let writeRateLabel: NSTextField
    private let ioChart: DualSparklineView
    private let sessionIOLabel: NSTextField

    private let smartStatusLabel: NSTextField
    private let smartWrittenLabel: NSTextField
    private let smartReadLabel: NSTextField
    private let smartTempLabel: NSTextField
    private let smartHealthLabel: NSTextField
    private let smartCyclesLabel: NSTextField
    private let smartHoursLabel: NSTextField

    init(width: CGFloat) {
        volumeNameLabel = makeLabel("Macintosh HD", font: .systemFont(ofSize: 13, weight: .semibold))
        usageBar = PillBarView()
        usageBar.fillColor = Theme.cpu
        usedPctLabel = makeLabel("0% used", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold))
        availLabel = makeLabel("0 GB available", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        availLabel.alignment = .right
        usedTotalLabel = makeLabel("0 GB / 0 GB", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: Theme.secondaryText)
        purgeableLabel = makeLabel("0 GB purgeable", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: Theme.secondaryText)
        purgeableLabel.alignment = .right

        readRateLabel = makeLabel("0 B/s", font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold))
        writeRateLabel = makeLabel("0 B/s", font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold))
        ioChart = DualSparklineView()
        ioChart.primaryColor = Theme.cpu
        ioChart.secondaryColor = Theme.gpu
        ioChart.autoScaleFloor = 1_048_576.0 // 1 MB/s floor

        let (sessRow, sessLbl) = makeKeyValueRow(key: "This session", value: "↓ 0 B  ↑ 0 B", width: width)
        sessionIOLabel = sessLbl

        let (statusRow, statusLbl) = makeKeyValueRow(key: "Status", value: "--", width: width)
        let (writtenRow, writtenLbl) = makeKeyValueRow(key: "Total written", value: "--", width: width)
        let (readRow, readLbl) = makeKeyValueRow(key: "Total read", value: "--", width: width)
        let (tempRow, tempLbl) = makeKeyValueRow(key: "Temperature", value: "--", width: width)
        let (healthRow, healthLbl) = makeKeyValueRow(key: "Health", value: "--", width: width)
        let (cyclesRow, cyclesLbl) = makeKeyValueRow(key: "Power cycles", value: "--", width: width)
        let (hoursRow, hoursLbl) = makeKeyValueRow(key: "Power on hours", value: "--", width: width)
        smartStatusLabel = statusLbl
        smartWrittenLabel = writtenLbl
        smartReadLabel = readLbl
        smartTempLabel = tempLbl
        smartHealthLabel = healthLbl
        smartCyclesLabel = cyclesLbl
        smartHoursLabel = hoursLbl

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let volLeft = makeStack(
            [Symbol.iconView(name: "internaldrive", color: Theme.storage, size: 13.5), volumeNameLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let badges = makeStack(
            [BadgePillView(text: "APFS"), BadgePillView(text: "Internal")],
            orientation: .horizontal, alignment: .centerY, spacing: 4)
        let volHeader = makeRow([volLeft, NSView(), badges], width: width)

        usageBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            usageBar.widthAnchor.constraint(equalToConstant: width),
            usageBar.heightAnchor.constraint(equalToConstant: 7),
        ])
        let pctRow = makeRow([usedPctLabel, NSView(), availLabel], width: width)
        let subRow = makeRow([usedTotalLabel, NSView(), purgeableLabel], width: width)

        let ioTitle = makeLabel("Live activity", font: .systemFont(ofSize: 11, weight: .semibold),
                                color: Theme.secondaryText)
        let readCol = makeStack(
            [Symbol.iconView(name: "arrow.down", color: Theme.cpu, size: 12),
             makeStack([readRateLabel,
                        makeLabel("Read", font: .systemFont(ofSize: 10), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let writeCol = makeStack(
            [Symbol.iconView(name: "arrow.up", color: Theme.gpu, size: 12),
             makeStack([writeRateLabel,
                        makeLabel("Write", font: .systemFont(ofSize: 10), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let ioRates = makeStack([readCol, writeCol], orientation: .horizontal, alignment: .centerY, spacing: 12)
        ioRates.distribution = .fillEqually
        ioRates.translatesAutoresizingMaskIntoConstraints = false
        ioRates.widthAnchor.constraint(equalToConstant: width).isActive = true

        ioChart.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            ioChart.widthAnchor.constraint(equalToConstant: width),
            ioChart.heightAnchor.constraint(equalToConstant: 50),
        ])

        let smartTitle = makeLabel("SMART", font: .systemFont(ofSize: 11, weight: .semibold),
                                   color: Theme.secondaryText)

        let stack = makeStack(
            [volHeader, usageBar, pctRow, subRow, makeDetailDivider(width: width),
             ioTitle, ioRates, ioChart, sessRow, makeDetailDivider(width: width),
             smartTitle, statusRow, writtenRow, readRow, tempRow, healthRow, cyclesRow, hoursRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        volumeNameLabel.setText(m.diskVolumeName)
        usageBar.progress = m.diskPercent / 100.0
        usageBar.fillColor = m.diskPercent >= 90 ? Theme.hot
            : m.diskPercent >= 75 ? Theme.warn : Theme.cpu
        usedPctLabel.setText(format("%.0f%% used", m.diskPercent))
        availLabel.setText(format("%.0f GB available", m.diskFreeGB))
        usedTotalLabel.setText(format("%.0f GB / %.0f GB", m.diskUsedGB, m.diskTotalGB))
        purgeableLabel.setText(format("%.1f GB purgeable", m.diskPurgeableGB))

        readRateLabel.setText(formatRate(m.diskReadBps))
        writeRateLabel.setText(formatRate(m.diskWriteBps))
        ioChart.update(primary: m.diskReadPoints, secondary: m.diskWritePoints)
        sessionIOLabel.setText("↓ \(formatBytes(m.diskSessionReadBytes))   ↑ \(formatBytes(m.diskSessionWriteBytes))")

        if m.hasSmart {
            smartStatusLabel.setText(m.smartVerified ? "Verified" : "Warning")
            smartStatusLabel.setColor(m.smartVerified ? Theme.good : Theme.hot)
            smartWrittenLabel.setText(format("%.2f TB", m.smartTotalWrittenTB))
            smartReadLabel.setText(format("%.2f TB", m.smartTotalReadTB))
            smartTempLabel.setText(m.smartTempC > 0 ? "\(m.smartTempC) °C" : "--")
            smartHealthLabel.setText("\(m.smartHealthPercent)%")
            smartCyclesLabel.setText("\(m.smartPowerCycles)")
            smartHoursLabel.setText("\(m.smartPowerOnHours)")
        } else {
            smartStatusLabel.setText("Unavailable")
            smartStatusLabel.setColor(Theme.secondaryText)
            smartWrittenLabel.setText("--")
            smartReadLabel.setText("--")
            smartTempLabel.setText("--")
            smartHealthLabel.setText("--")
            smartCyclesLabel.setText("--")
            smartHoursLabel.setText("--")
        }
    }
}

// MARK: - 4. Power detail view (System power chart, SoC breakdown, Adapter, Fan)

final class PowerDetailView: NSView {
    private let systemValueLabel: NSTextField
    private let powerChart: SparklineView
    private let socTotalLabel: NSTextField
    private let cpuPowerLabel: NSTextField
    private let gpuPowerLabel: NSTextField
    private let anePowerLabel: NSTextField
    private let dramPowerLabel: NSTextField
    private let adapterValueLabel: NSTextField
    private let fanValueLabel: NSTextField
    private let thermalValueLabel: NSTextField

    init(width: CGFloat) {
        systemValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 16, weight: .bold))
        systemValueLabel.alignment = .right

        powerChart = SparklineView()
        powerChart.lineColor = Theme.storage
        powerChart.autoScale = true
        powerChart.autoScaleFloor = 5.0

        let (socRow, socLbl) = makeKeyValueRow(key: "SoC package", value: "-- W", width: width)
        let (cpuRow, cpuLbl) = makeKeyValueRow(key: "CPU", value: "-- W", width: width)
        let (gpuRow, gpuLbl) = makeKeyValueRow(key: "GPU", value: "-- W", width: width)
        let (aneRow, aneLbl) = makeKeyValueRow(key: "ANE", value: "-- W", width: width)
        let (dramRow, dramLbl) = makeKeyValueRow(key: "DRAM", value: "-- W", width: width)
        socTotalLabel = socLbl
        cpuPowerLabel = cpuLbl
        gpuPowerLabel = gpuLbl
        anePowerLabel = aneLbl
        dramPowerLabel = dramLbl

        adapterValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        adapterValueLabel.alignment = .right

        let (fanRow, fanLbl) = makeKeyValueRow(key: "Fan", value: "-- RPM", width: width)
        let (thermRow, thermLbl) = makeKeyValueRow(key: "Thermal pressure", value: "Normal", width: width)
        fanValueLabel = fanLbl
        thermalValueLabel = thermLbl

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let sysLeft = makeStack(
            [Symbol.iconView(name: "bolt.fill", color: Theme.storage, size: 14),
             makeLabel("System", font: .systemFont(ofSize: 13.5, weight: .semibold))],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let sysHeader = makeRow([sysLeft, NSView(), systemValueLabel], width: width)

        powerChart.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            powerChart.widthAnchor.constraint(equalToConstant: width),
            powerChart.heightAnchor.constraint(equalToConstant: 56),
        ])

        let breakdownTitle = makeLabel("SoC breakdown", font: .systemFont(ofSize: 11, weight: .semibold),
                                       color: Theme.secondaryText)

        let adapterLeft = makeStack(
            [Symbol.iconView(name: "powerplug.fill", color: Theme.cpu, size: 13.5),
             makeStack([makeLabel("Adapter", font: .systemFont(ofSize: 12.5, weight: .medium)),
                        makeLabel("Plugged in", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 7)
        let adapterRow = makeRow([adapterLeft, NSView(), adapterValueLabel], width: width)

        let stack = makeStack(
            [sysHeader, powerChart, makeDetailDivider(width: width),
             breakdownTitle, socRow, cpuRow, gpuRow, aneRow, dramRow,
             makeDetailDivider(width: width), adapterRow,
             makeDetailDivider(width: width), fanRow, thermRow],
            orientation: .vertical, alignment: .leading, spacing: 5.5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        if m.hasSmcSystemPower {
            systemValueLabel.setText(format("%.1f W", m.smcSystemPowerW))
        } else if m.hasSystemPower {
            systemValueLabel.setText(format("%.1f W", m.systemPowerW))
        } else {
            systemValueLabel.setText("-- W")
        }
        powerChart.update(values: m.powerPoints)

        if m.hasSystemPower {
            socTotalLabel.setText(format("%.1f W", m.systemPowerW))
            cpuPowerLabel.setText(format("%.2f W", m.cpuPowerW))
            gpuPowerLabel.setText(format("%.2f W", m.gpuPowerW))
            anePowerLabel.setText(format("%.2f W", m.anePowerW))
            dramPowerLabel.setText(format("%.2f W", m.dramPowerW))
        } else {
            socTotalLabel.setText("--")
            cpuPowerLabel.setText("--")
            gpuPowerLabel.setText("--")
            anePowerLabel.setText("--")
            dramPowerLabel.setText("--")
        }

        if m.hasAdapterPower {
            adapterValueLabel.setText(format("%.1f W", m.adapterPowerW))
        } else if m.hasSmcSystemPower {
            adapterValueLabel.setText(format("%.1f W", m.smcSystemPowerW))
        } else {
            adapterValueLabel.setText("AC")
        }

        if m.hasFan {
            fanValueLabel.setText(m.fanMaxRPM > 0
                                  ? format("%.0f / %.0f RPM", m.fanRPM, m.fanMaxRPM)
                                  : format("%.0f RPM", m.fanRPM))
        } else {
            fanValueLabel.setText("--")
        }

        let (thermalText, thermalColor): (String, NSColor)
        switch ProcessInfo.processInfo.thermalState {
        case .fair:     (thermalText, thermalColor) = ("Fair", Theme.warn)
        case .serious:  (thermalText, thermalColor) = ("Serious", Theme.warn)
        case .critical: (thermalText, thermalColor) = ("Critical", Theme.hot)
        default:        (thermalText, thermalColor) = ("Normal", Theme.good)
        }
        thermalValueLabel.setText(thermalText)
        thermalValueLabel.setColor(thermalColor)
    }
}
