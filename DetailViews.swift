import AppKit
import os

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
    line.constrain(width: width, height: 1)
    return line
}

private func makeKeyValueRow(key: String, value: String, width: CGFloat) -> (NSStackView, NSTextField) {
    let keyLabel = makeLabel(key, font: .systemFont(ofSize: 11.5), color: Theme.secondaryText)
    let valLabel = makeLabel(value, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
    valLabel.alignment = .right
    let row = makeRow([keyLabel, NSView(), valLabel], width: width)
    return (row, valLabel)
}

private func makeTempCard(icon: String, title: String, width: CGFloat)
    -> (CardView, NSTextField, NSTextField) {
    let card = CardView()
    card.translatesAutoresizingMaskIntoConstraints = false
    let header = makeStack(
        [Symbol.iconView(name: icon, color: Theme.secondaryText, size: 11.5),
         makeLabel(title, font: .systemFont(ofSize: 11, weight: .medium), color: Theme.secondaryText)],
        orientation: .horizontal, alignment: .centerY, spacing: 4)
    let valueLabel = makeLabel("-- °C", font: .monospacedDigitSystemFont(ofSize: 17, weight: .bold))
    let subLabel = makeLabel("--", font: .monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
                             color: Theme.secondaryText)
    let stack = makeStack([header, valueLabel, subLabel],
                          orientation: .vertical, alignment: .centerX, spacing: 2)
    stack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(stack)
    NSLayoutConstraint.activate([
        card.widthAnchor.constraint(equalToConstant: width),
        stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
        stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        stack.centerXAnchor.constraint(equalTo: card.centerXAnchor),
    ])
    card.setAccessibilityLabel(title)
    return (card, valueLabel, subLabel)
}

/// Sublabel for a hotspot card: representative-tier median plus the raw
/// (unsmoothed) hotspot peak, or the fallback source when the primary
/// tier is unavailable. Source ids are MM_TEMP_SOURCE_* from the sampler.
private func hotspotSublabel(reading: MMTempReading, representative: MMTempReading,
                             fallbackText: String, lastText: String) -> String {
    guard reading.available else { return "unavailable" }
    if reading.source == MM_TEMP_SOURCE_FALLBACK { return fallbackText }
    if reading.source == MM_TEMP_SOURCE_LAST { return lastText }
    let median = representative.available
        ? format("median %.0f°", representative.celsius) : "median --"
    return "\(median) · raw peak \(format("%.0f°", reading.rawCelsius))"
}

// MARK: - 1. System detail view (temperatures, charts, Memory breakdown, Uptime)

final class SystemDetailView: NSView {
    private let pTempLabel: NSTextField
    private let pTempSubLabel: NSTextField
    private let eTempLabel: NSTextField
    private let eTempSubLabel: NSTextField
    private let gpuTempLabel: NSTextField
    private let gpuTempSubLabel: NSTextField
    private let socTempLabel: NSTextField
    private let socTempSubLabel: NSTextField
    private let ssdTempLabel: NSTextField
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
        let (pCard, pTemp, pSub) = makeTempCard(icon: "cpu", title: "CPU P hotspot", width: cardWidth)
        let (eCard, eTemp, eSub) = makeTempCard(icon: "cpu", title: "CPU E hotspot", width: cardWidth)
        let (gpuCard, gpuTemp, gpuSub) = makeTempCard(icon: "cube", title: "GPU hotspot", width: cardWidth)
        let (socCard, socTemp, socSub) = makeTempCard(icon: "memorychip", title: "SoC/PMU die", width: cardWidth)
        pTempLabel = pTemp
        pTempSubLabel = pSub
        eTempLabel = eTemp
        eTempSubLabel = eSub
        gpuTempLabel = gpuTemp
        gpuTempSubLabel = gpuSub
        socTempLabel = socTemp
        socTempSubLabel = socSub
        let (ssdRow, ssdLbl) = makeKeyValueRow(key: "SSD", value: "-- °C", width: width)
        ssdTempLabel = ssdLbl

        cpuBar = PillBarView()
        cpuBar.fillColor = Theme.cpu
        cpuPctLabel = makeLabel("0.00%", font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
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
        let tempRow1 = makeStack([pCard, eCard], orientation: .horizontal, alignment: .centerY, spacing: 8)
        let tempRow2 = makeStack([gpuCard, socCard], orientation: .horizontal, alignment: .centerY, spacing: 8)

        let usageTitle = makeLabel("Hardware usage", font: .systemFont(ofSize: 11, weight: .semibold),
                                   color: Theme.secondaryText)

        let cpuLabel = makeLabel("CPU", font: .systemFont(ofSize: 12, weight: .medium))
        cpuLabel.constrain(width: 36)
        cpuBar.constrain(width: width - 102, height: 6)
        let cpuBarRow = makeRow([cpuLabel, cpuBar, NSView(), cpuPctLabel], width: width, spacing: 6)

        cpuChart.constrain(width: width, height: 36)

        coreBars.constrain(width: 182, height: 26)
        let coreRow = makeRow([coreBars, NSView(), cpuClusterLabel], width: width)

        let gpuLabel = makeLabel("GPU", font: .systemFont(ofSize: 12, weight: .medium))
        gpuLabel.constrain(width: 36)
        gpuBar.constrain(width: width - 102, height: 6)
        let gpuBarRow = makeRow([gpuLabel, gpuBar, NSView(), gpuPctLabel], width: width, spacing: 6)

        gpuChart.constrain(width: width, height: 36)

        let memTitle = makeLabel("Memory", font: .systemFont(ofSize: 11, weight: .semibold),
                                 color: Theme.secondaryText)
        let memPressureLeft = makeStack(
            [makeLabel("Pressure", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText),
             pressureBadge],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let memTopRow = makeRow([memPressureLeft, NSView(), memTotalLabel], width: width)

        memChart.constrain(width: width, height: 34)

        let uptimeRow = makeStack(
            [Symbol.iconView(name: "clock", color: Theme.secondaryText, size: 12), uptimeLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let stack = makeStack(
            [tempTitle, tempRow1, tempRow2, ssdRow, makeDetailDivider(width: width),
             usageTitle, cpuBarRow, cpuChart, coreRow, gpuBarRow, gpuChart, makeDetailDivider(width: width),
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
        // Honest labels: cluster hotspots (smoothed max), SoC/PMU die
        // median, SSD median. Unavailable readings show "--", never 0 or
        // another sensor's value.
        pTempLabel.setText(m.pCoreHotspot.tempText)
        pTempSubLabel.setText(hotspotSublabel(
            reading: m.pCoreHotspot, representative: m.pCoreRepresentative,
            fallbackText: "TCMz fallback", lastText: "middle-tier median"))
        eTempLabel.setText(m.eCoreHotspot.tempText)
        eTempSubLabel.setText(hotspotSublabel(
            reading: m.eCoreHotspot, representative: m.eCoreRepresentative,
            fallbackText: "middle-tier median", lastText: "representative median"))
        gpuTempLabel.setText(m.gpuHotspot.tempText)
        gpuTempSubLabel.setText(hotspotSublabel(
            reading: m.gpuHotspot, representative: m.gpuRepresentative,
            fallbackText: "representative median", lastText: "representative median"))
        socTempLabel.setText(m.socDie.tempText)
        socTempSubLabel.setText(!m.socDie.available ? "unavailable"
            : m.socDie.source == MM_TEMP_SOURCE_FALLBACK ? "SMC TPD median"
            : m.pmu2Die.available ? format("PMU2 die %.0f°", m.pmu2Die.celsius)
            : "PMU tdie median")
        ssdTempLabel.setText(m.ssdTemp.tempText)

        cpuBar.progress = m.cpuAvailable ? m.cpuUsage / 100.0 : 0
        cpuPctLabel.setText(m.cpuAvailable ? format("%.2f%%", m.cpuUsage) : "N/A")
        cpuChart.update(values: m.cpuPoints)
        let corePoints = m.cpuAvailable ? m.cpuCorePoints : []
        coreBars.update(values: corePoints)
        if m.cpuAvailable && corePoints.count == 10 {
            let effAvg = corePoints.prefix(6).reduce(0, +) / 6.0
            let perfAvg = corePoints.dropFirst(6).prefix(4).reduce(0, +) / 4.0
            cpuClusterLabel.setText(format("E %.1f%% · P %.1f%%", effAvg, perfAvg))
        } else {
            cpuClusterLabel.setText(m.cpuAvailable ? "\(m.coreCount) cores" : "N/A")
        }

        gpuBar.progress = m.gpuAvailable ? m.gpuUsage / 100.0 : 0
        gpuPctLabel.setText(m.gpuAvailable ? format("%.0f%%", m.gpuUsage) : "N/A")
        gpuChart.update(values: m.gpuPoints)

        let pressure = m.memoryAvailable ? m.memoryPressureText : "Unavailable"
        let pColor: NSColor = !m.memoryAvailable ? Theme.secondaryText
            : pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : Theme.good
        pressureBadge.label.setText("● \(pressure)")
        pressureBadge.label.setColor(pColor)
        pressureBadge.pillColor = pColor.withAlphaComponent(0.16)

        memTotalLabel.setText(m.memoryAvailable
            ? format("%.2f / %.0f GB", m.memoryUsedGB, m.memoryTotalGB) : "N/A")
        memAppLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memAppGB) : "N/A")
        memWiredLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memWiredGB) : "N/A")
        memCompLabel.setText(m.memoryAvailable
            ? (m.memCompressedGB < 1.0
                ? format("%.0f MB", m.memCompressedGB * 1024.0)
                : format("%.2f GB", m.memCompressedGB)) : "N/A")
        memCacheLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memCachedGB) : "N/A")
        memSwapLabel.setText(!m.swapAvailable ? "N/A"
            : m.swapUsedGB > 0.001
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
    private var speedCancelled: OSAllocatedUnfairLock<Bool>?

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
        ratesRow.constrain(width: width)

        dualChart.constrain(width: width, height: 64)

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
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        speedCancelled?.withLock { $0 = true }
        if let proc = speedProcess, proc.isRunning {
            proc.terminate()
        }
    }

    func update(with m: MMMonitorSnapshot) {
        downValueLabel.setText(m.networkAvailable ? formatRate(m.netInBps) : "N/A")
        upValueLabel.setText(m.networkAvailable ? formatRate(m.netOutBps) : "N/A")
        dualChart.update(primary: m.netInPoints, secondary: m.netOutPoints)
        sessionLabel.setText(m.networkAvailable
            ? "↓ \(formatBytes(m.netSessionInBytes))   ↑ \(formatBytes(m.netSessionOutBytes))"
            : "Session totals unavailable")

        if !m.networkIPAvailable {
            ipEthLabel.setText("IP unavailable")
            ipWifiLabel.setText("IP unavailable")
            ipEthLabel.isHidden = false
            ipWifiLabel.isHidden = false
        } else {
            if m.ethConnected {
                let speed = m.ethLinkSpeedBps > 0 ? " · \(formatLinkSpeed(m.ethLinkSpeedBps))" : ""
                ipEthLabel.setText("\(m.ethIPAddressText) (Ethernet\(speed))")
                ipEthLabel.isHidden = false
            } else {
                ipEthLabel.isHidden = true
            }

            if m.wifiConnected {
                ipWifiLabel.setText("\(m.wifiIPAddressText) (Wi-Fi · \(m.wifiRSSI) dBm)")
                ipWifiLabel.isHidden = false
            } else if !m.ethConnected {
                ipWifiLabel.setText("Offline")
                ipWifiLabel.isHidden = false
            } else {
                ipWifiLabel.isHidden = true
            }
        }
    }

    @objc private func toggleSpeedTest() {
        if let proc = speedProcess {
            speedCancelled?.withLock { $0 = true }
            speedCancelled = nil
            speedProcess = nil
            if proc.isRunning { proc.terminate() }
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
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        speedProcess = proc
        speedCancelled = cancelled

        DispatchQueue.global(qos: .utility).async { [weak self] in
            if cancelled.withLock({ $0 }) { return }
            do {
                try proc.run()
                if cancelled.withLock({ $0 }) {
                    proc.terminate()
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let resultText = Self.parseNetworkQuality(data)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.speedProcess === proc else { return }
                    self.speedProcess = nil
                    self.speedCancelled = nil
                    self.speedButton.title = " Speed test"
                    self.speedButton.isActive = false
                    self.speedResultLabel.setText(resultText)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.speedProcess === proc else { return }
                    self.speedProcess = nil
                    self.speedCancelled = nil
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
        guard let dlBps = json["dl_throughput"] as? Double,
              let ulBps = json["ul_throughput"] as? Double,
              dlBps.isFinite, ulBps.isFinite,
              dlBps >= 0, ulBps >= 0,
              dlBps > 0 || ulBps > 0 else { return "Failed" }
        let dlMbps = dlBps / 1_000_000.0
        let ulMbps = ulBps / 1_000_000.0
        return format("↓ %.0f · ↑ %.0f Mbps", dlMbps, ulMbps)
    }
}

// MARK: - 3. Disk detail view (Usage + purgeable, Live I/O + session, NVMe SMART)

final class DiskDetailView: NSView {
    private let volumeNameLabel: NSTextField
    private let formatBadge: BadgePillView
    private let locationBadge: BadgePillView
    private let usageBar: PillBarView
    private let usedPctLabel: NSTextField
    private let availLabel: NSTextField
    private let usedTotalLabel: NSTextField
    private let purgeableLabel: NSTextField

    private let readRateLabel: NSTextField
    private let writeRateLabel: NSTextField
    private let ioChart: DualSparklineView
    private let sessionIOLabel: NSTextField

    private let smartTitleLabel: NSTextField
    private let smartStatusLabel: NSTextField
    private let smartWrittenLabel: NSTextField
    private let smartReadLabel: NSTextField
    private let smartTempLabel: NSTextField
    private let smartWearLabel: NSTextField
    private let smartSpareLabel: NSTextField
    private let smartMediaLabel: NSTextField
    private let smartCyclesLabel: NSTextField
    private let smartHoursLabel: NSTextField

    init(width: CGFloat) {
        volumeNameLabel = makeLabel("Macintosh HD", font: .systemFont(ofSize: 13, weight: .semibold))
        formatBadge = BadgePillView(text: "")
        formatBadge.isHidden = true
        locationBadge = BadgePillView(text: "")
        locationBadge.isHidden = true
        usageBar = PillBarView()
        usageBar.fillColor = Theme.storage
        usedPctLabel = makeLabel("0% used", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold))
        availLabel = makeLabel("0 GB available", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        availLabel.alignment = .right
        usedTotalLabel = makeLabel("0 GB / 0 GB", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: Theme.secondaryText)
        purgeableLabel = makeLabel("0 GB purgeable", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: Theme.secondaryText)
        purgeableLabel.alignment = .right

        readRateLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold))
        writeRateLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold))
        ioChart = DualSparklineView()
        ioChart.primaryColor = Theme.cpu
        ioChart.secondaryColor = Theme.gpu
        ioChart.autoScaleFloor = 1_048_576.0 // 1 MB/s floor
        ioChart.primaryLabel = "Read"
        ioChart.secondaryLabel = "Write"

        let (sessRow, sessLbl) = makeKeyValueRow(key: "Session (all drives)", value: "↓ 0 B  ↑ 0 B", width: width)
        sessionIOLabel = sessLbl

        smartTitleLabel = makeLabel("SMART · Internal SSD", font: .systemFont(ofSize: 11, weight: .semibold),
                                    color: Theme.secondaryText)
        let (statusRow, statusLbl) = makeKeyValueRow(key: "Status", value: "--", width: width)
        let (writtenRow, writtenLbl) = makeKeyValueRow(key: "Total written", value: "--", width: width)
        let (readRow, readLbl) = makeKeyValueRow(key: "Total read", value: "--", width: width)
        let (tempRow, tempLbl) = makeKeyValueRow(key: "Temperature", value: "--", width: width)
        let (wearRow, wearLbl) = makeKeyValueRow(key: "Wear remaining", value: "--", width: width)
        let (spareRow, spareLbl) = makeKeyValueRow(key: "Available spare", value: "--", width: width)
        let (mediaRow, mediaLbl) = makeKeyValueRow(key: "Media errors", value: "--", width: width)
        let (cyclesRow, cyclesLbl) = makeKeyValueRow(key: "Power cycles", value: "--", width: width)
        let (hoursRow, hoursLbl) = makeKeyValueRow(key: "Power on hours", value: "--", width: width)
        smartStatusLabel = statusLbl
        smartWrittenLabel = writtenLbl
        smartReadLabel = readLbl
        smartTempLabel = tempLbl
        smartWearLabel = wearLbl
        smartSpareLabel = spareLbl
        smartMediaLabel = mediaLbl
        smartCyclesLabel = cyclesLbl
        smartHoursLabel = hoursLbl

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let volLeft = makeStack(
            [Symbol.iconView(name: "internaldrive", color: Theme.storage, size: 13.5), volumeNameLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let badges = makeStack(
            [formatBadge, locationBadge],
            orientation: .horizontal, alignment: .centerY, spacing: 4)
        let volHeader = makeRow([volLeft, NSView(), badges], width: width)

        usageBar.constrain(width: width, height: 7)
        let pctRow = makeRow([usedPctLabel, NSView(), availLabel], width: width)
        let subRow = makeRow([usedTotalLabel, NSView(), purgeableLabel], width: width)

        let ioTitle = makeLabel("Live activity · all physical drives", font: .systemFont(ofSize: 11, weight: .semibold),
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
        ioRates.constrain(width: width)

        ioChart.constrain(width: width, height: 50)

        let stack = makeStack(
            [volHeader, usageBar, pctRow, subRow, makeDetailDivider(width: width),
             ioTitle, ioRates, ioChart, sessRow, makeDetailDivider(width: width),
             smartTitleLabel, statusRow, writtenRow, readRow, tempRow, wearRow,
             spareRow, mediaRow, cyclesRow, hoursRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        volumeNameLabel.setText(m.diskVolumeName)
        // Badges are root-volume metadata; unknown values are omitted,
        // never replaced with a hardcoded APFS/Internal guess.
        let formatText = m.diskFormatText
        formatBadge.label.setText(formatText.count > 24
            ? String(formatText.prefix(23)) + "…" : formatText)
        formatBadge.isHidden = formatText.isEmpty
        locationBadge.label.setText(m.diskVolumeIsInternal ? "Internal" : "External")
        locationBadge.isHidden = !m.diskVolumeInternalKnown
        usageBar.progress = m.diskAvailable ? m.diskPercent / 100.0 : 0
        usageBar.fillColor = m.diskAvailable ? Theme.diskUsageColor(percent: m.diskPercent) : Theme.secondaryText
        usedPctLabel.setText(m.diskAvailable ? format("%.0f%% used", m.diskPercent) : "N/A")
        availLabel.setText(m.diskAvailable ? format("%.0f GB available", m.diskFreeGB) : "N/A")
        usedTotalLabel.setText(m.diskAvailable
            ? format("%.0f GB / %.0f GB", m.diskUsedGB, m.diskTotalGB) : "N/A")
        purgeableLabel.setText(m.diskAvailable ? format("%.1f GB purgeable", m.diskPurgeableGB) : "N/A")

        // Rate N/A (first sample, wake, plug/unplug, reset, long gap) is
        // distinct from a measured 0 B/s; session totals can still be valid.
        readRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskReadBps) : "N/A")
        writeRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskWriteBps) : "N/A")
        ioChart.update(primary: m.diskReadPoints, secondary: m.diskWritePoints)
        sessionIOLabel.setText(m.diskIOAvailable
            ? "↓ \(formatBytes(m.diskSessionReadBytes))   ↑ \(formatBytes(m.diskSessionWriteBytes))"
            : "Session totals unavailable")

        let model = m.smartModelText
        smartTitleLabel.setText(model.isEmpty
            ? "SMART · Internal SSD"
            : "SMART · Internal SSD · \(model.count > 28 ? String(model.prefix(27)) + "…" : model)")
        if m.hasSmart {
            if m.smartStatusOK {
                smartStatusLabel.setText("OK")
            } else if m.smartCriticalWarning != 0 {
                smartStatusLabel.setText(format("Warning · critical 0x%02X", UInt32(m.smartCriticalWarning)))
            } else {
                smartStatusLabel.setText("Warning")
            }
            smartStatusLabel.setColor(m.smartStatusOK ? Theme.good : Theme.hot)
            smartWrittenLabel.setText(format("%.2f TB", m.smartTotalWrittenTB))
            smartReadLabel.setText(format("%.2f TB", m.smartTotalReadTB))
            smartTempLabel.setText(m.smartTempC > 0 ? "\(m.smartTempC) °C" : "--")
            smartWearLabel.setText("\(m.smartWearRemainingPercent)% · \(m.smartPercentageUsed)% used")
            smartSpareLabel.setText("\(m.smartAvailableSparePercent)% · threshold \(m.smartAvailableSpareThresholdPercent)%")
            smartMediaLabel.setText("\(m.smartMediaErrors)")
            smartCyclesLabel.setText("\(m.smartPowerCycles)")
            smartHoursLabel.setText("\(m.smartPowerOnHours)")
        } else {
            smartStatusLabel.setText("Unavailable")
            smartStatusLabel.setColor(Theme.secondaryText)
            smartWrittenLabel.setText("--")
            smartReadLabel.setText("--")
            smartTempLabel.setText("--")
            smartWearLabel.setText("--")
            smartSpareLabel.setText("--")
            smartMediaLabel.setText("--")
            smartCyclesLabel.setText("--")
            smartHoursLabel.setText("--")
        }
    }
}

// MARK: - 4. Power detail view (System power chart, SoC breakdown, Adapter, Fan)

final class PowerDetailView: NSView {
    private let systemIcon: NSImageView
    private let systemTitleLabel: NSTextField
    private let historyLabel: NSTextField
    private let systemValueLabel: NSTextField
    private let powerChart: SparklineView
    private let socTotalLabel: NSTextField
    private let cpuPowerLabel: NSTextField
    private let gpuPowerLabel: NSTextField
    private let anePowerLabel: NSTextField
    private let dramPowerLabel: NSTextField
    private let adapterIcon: NSImageView
    private let adapterSublabel: NSTextField
    private let adapterValueLabel: NSTextField
    private let fanValueLabel: NSTextField
    private let thermalValueLabel: NSTextField

    init(width: CGFloat) {
        systemIcon = Symbol.iconView(name: "bolt.fill", color: Theme.secondaryText, size: 14)
        systemTitleLabel = makeLabel("Power", font: .systemFont(ofSize: 13.5, weight: .semibold))
        historyLabel = makeLabel("History \u{00B7} unavailable",
                                 font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        systemValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 16, weight: .bold))
        systemValueLabel.alignment = .right

        powerChart = SparklineView()
        powerChart.lineColor = Theme.storage
        powerChart.autoScale = true
        powerChart.autoScaleFloor = 5.0
        // Power points land on the 5-6 s power cadence (~5-6 min span,
        // named in historyLabel), not the 2 s cadence behind "2m".
        powerChart.showSpanBadge = false
        powerChart.setAccessibilityLabel("Power history")
        powerChart.accessibilityValueFormatter = { format("%.1f W", $0) }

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

        adapterIcon = Symbol.iconView(name: "powerplug.fill", color: Theme.secondaryText, size: 13.5)
        adapterSublabel = makeLabel("Power unavailable",
                                    font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        adapterValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        adapterValueLabel.alignment = .right

        let (fanRow, fanLbl) = makeKeyValueRow(key: "Fan", value: "-- RPM", width: width)
        let (thermRow, thermLbl) = makeKeyValueRow(key: "Thermal pressure", value: "Normal", width: width)
        fanValueLabel = fanLbl
        thermalValueLabel = thermLbl

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let sysLeft = makeStack(
            [systemIcon,
             makeStack([systemTitleLabel, historyLabel],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let sysHeader = makeRow([sysLeft, NSView(), systemValueLabel], width: width)

        powerChart.constrain(width: width, height: 56)

        let breakdownTitle = makeLabel("SoC breakdown", font: .systemFont(ofSize: 11, weight: .semibold),
                                       color: Theme.secondaryText)

        let adapterLeft = makeStack(
            [adapterIcon,
             makeStack([makeLabel("Adapter", font: .systemFont(ofSize: 12.5, weight: .medium)),
                        adapterSublabel],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 7)
        let adapterRow = makeRow([adapterLeft, NSView(), adapterValueLabel], width: width)

        let stack = makeStack(
            [sysHeader, powerChart, makeDetailDivider(width: width),
             breakdownTitle, socRow, cpuRow, gpuRow, aneRow, dramRow,
             makeDetailDivider(width: width), adapterRow,
             makeDetailDivider(width: width), fanRow, thermRow],
            orientation: .vertical, alignment: .leading, spacing: 5.5)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        // Headline from the shared presentation; chart label names the
        // history's own locked source, which may lag the headline
        // while that source is failing toward the relock bound.
        let power = m.powerPresentation
        systemTitleLabel.setText(power.label)
        systemValueLabel.setText(power.available
            ? format("%.1f W", power.watts) : "-- W")
        systemIcon.setTint(Theme.powerColor(severity: power.severity))
        historyLabel.setText(m.powerHistoryLabel)
        powerChart.setAccessibilityLabel(m.powerHistoryLabel)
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

        adapterSublabel.setText(m.adapterPowerLabel)
        adapterIcon.setTint(m.hasAdapterPower ? Theme.cpu : Theme.secondaryText)
        if m.hasAdapterPower {
            adapterValueLabel.setText(format("%.1f W", m.adapterPowerW))
        } else {
            adapterValueLabel.setText("--")
        }

        if m.hasFan {
            fanValueLabel.setText(m.fanMaxRPM > 0
                                  ? format("%.0f / %.0f RPM", m.fanRPM, m.fanMaxRPM)
                                  : format("%.0f RPM", m.fanRPM))
        } else {
            fanValueLabel.setText("--")
        }

        let thermal = Theme.thermalStatus()
        thermalValueLabel.setText(thermal.label)
        thermalValueLabel.setColor(thermal.color)
    }
}
