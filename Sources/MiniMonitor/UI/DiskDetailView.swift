import AppKit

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
    private let ioTitleLabel: NSTextField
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
        volumeNameLabel = makeLabel("Unknown volume", font: .systemFont(ofSize: 13.5, weight: .semibold))
        formatBadge = BadgePillView(text: "")
        formatBadge.isHidden = true
        locationBadge = BadgePillView(text: "")
        locationBadge.isHidden = true
        usageBar = PillBarView()
        usageBar.fillColor = Theme.storage
        usageBar.setAccessibilityLabel("Storage usage")
        usedPctLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold))
        availLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        availLabel.alignment = .right
        usedTotalLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: Theme.secondaryText)
        purgeableLabel = makeLabel("Purgeable N/A", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), color: Theme.secondaryText)
        purgeableLabel.alignment = .right

        readRateLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 14.5, weight: .bold))
        writeRateLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 14.5, weight: .bold))
        ioChart = DualSparklineView()
        ioChart.primaryColor = Theme.cpu
        ioChart.secondaryColor = Theme.good
        ioChart.autoScaleFloor = 1_000_000.0 // 1 MB/s floor
        ioChart.primaryLabel = "Read"
        ioChart.secondaryLabel = "Write"
        ioChart.spanLabel = "2m"
        ioChart.accessibilityBaseLabel = "Disk I/O history, all physical drives"
        ioTitleLabel = makeSectionTitle("Live Activity")
        ioTitleLabel.setAccessibilityLabel("Live Activity, all physical drives")

        let (sessRow, sessLbl) = makeKeyValueRow(key: "Session (All Drives)", value: "N/A", width: width)
        sessionIOLabel = sessLbl

        smartTitleLabel = makeSectionTitle("SMART · Internal SSD")
        let (statusRow, statusLbl) = makeKeyValueRow(key: "Status", value: "--", width: width)
        let (writtenRow, writtenLbl) = makeKeyValueRow(key: "Total Written", value: "--", width: width)
        let (readRow, readLbl) = makeKeyValueRow(key: "Total Read", value: "--", width: width)
        let (tempRow, tempLbl) = makeKeyValueRow(key: "Temperature", value: "--", width: width)
        let (wearRow, wearLbl) = makeKeyValueRow(key: "Wear Remaining", value: "--", width: width)
        let (spareRow, spareLbl) = makeKeyValueRow(key: "Available Spare", value: "--", width: width)
        let (mediaRow, mediaLbl) = makeKeyValueRow(key: "Media Errors", value: "--", width: width)
        let (cyclesRow, cyclesLbl) = makeKeyValueRow(key: "Power Cycles", value: "--", width: width)
        let (hoursRow, hoursLbl) = makeKeyValueRow(key: "Power-On Hours", value: "--", width: width)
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

        let readCol = makeStack(
            [Symbol.iconView(name: "arrow.down", color: Theme.cpu, size: 12),
             makeStack([readRateLabel,
                        makeLabel("Read", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let writeCol = makeStack(
            [Symbol.iconView(name: "arrow.up", color: Theme.good, size: 12),
             makeStack([writeRateLabel,
                        makeLabel("Write", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let ioRates = makeStack([readCol, writeCol], orientation: .horizontal, alignment: .centerY, spacing: 12)
        ioRates.distribution = .fillEqually
        ioRates.constrain(width: width)

        ioChart.constrain(width: width, height: 50)

        let stack = makeStack(
            [volHeader, usageBar, pctRow, subRow, makeDetailDivider(width: width),
             ioTitleLabel, ioRates, ioChart, sessRow, makeDetailDivider(width: width),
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
        usageBar.update(progress: m.diskPercent / 100.0, available: m.diskAvailable)
        usageBar.setAccessibilityHelpIfChanged(m.diskAvailable ? nil : "Startup disk statistics unavailable")
        usageBar.fillColor = m.diskAvailable ? Theme.diskUsageColor(percent: m.diskPercent) : Theme.secondaryText
        usedPctLabel.setText(m.diskAvailable ? format("%.0f%% used", m.diskPercent) : "N/A")
        availLabel.setText(m.diskAvailable ? format("%.0f GB available", m.diskFreeGB) : "N/A")
        usedTotalLabel.setText(m.diskAvailable
            ? format("%.0f GB / %.0f GB", m.diskUsedGB, m.diskTotalGB) : "N/A")
        purgeableLabel.setText(m.diskAvailable && m.diskPurgeableAvailable
            ? format("%.1f GB purgeable", m.diskPurgeableGB)
            : "Purgeable N/A")

        // Rate N/A is distinct from a measured 0 B/s; the title names
        // the proven reason (new baseline, drive-set change, counter
        // reset, sample interval, or a failed drive scan) while session
        // totals stay valid whenever the enumeration itself succeeded.
        readRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskReadBps) : "N/A")
        writeRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskWriteBps) : "N/A")
        let ioReason = diskIOUnavailableLabel(m.diskIOUnavailableReason)
        if m.diskIORateAvailable {
            // Visible title stays short; the all-drives scope lives
            // in the accessibility label, the chart's base label,
            // and the Session (All Drives) row below.
            ioTitleLabel.setText("Live Activity")
            ioTitleLabel.setAccessibilityLabelIfChanged(
                "Live Activity, all physical drives")
            readRateLabel.setAccessibilityHelpIfChanged(nil)
            writeRateLabel.setAccessibilityHelpIfChanged(nil)
        } else if m.diskIOAvailable {
            ioTitleLabel.setText("Live Activity · rate N/A")
            ioTitleLabel.setAccessibilityLabelIfChanged(
                "Live Activity, all physical drives, rate unavailable: \(ioReason)")
            readRateLabel.setAccessibilityHelpIfChanged("Rate unavailable: \(ioReason)")
            writeRateLabel.setAccessibilityHelpIfChanged("Rate unavailable: \(ioReason)")
        } else {
            ioTitleLabel.setText("Live Activity unavailable")
            ioTitleLabel.setAccessibilityLabelIfChanged(
                "Live Activity unavailable: \(ioReason)")
            readRateLabel.setAccessibilityHelpIfChanged("Disk I/O unavailable: \(ioReason)")
            writeRateLabel.setAccessibilityHelpIfChanged("Disk I/O unavailable: \(ioReason)")
        }
        ioChart.update(primary: m.diskReadPoints, secondary: m.diskWritePoints)
        sessionIOLabel.setText(m.diskIOAvailable
            ? "↓ \(formatBytes(m.diskSessionReadBytes))   ↑ \(formatBytes(m.diskSessionWriteBytes))"
            : "Unavailable (\(ioReason))")

        let model = m.smartModelText
        // Short visible title: model suffix only (APPLE SSD prefix
        // dropped). Full scope + model stay in the accessibility
        // label and accessibility help.
        let shortModel = model.hasPrefix("APPLE SSD ")
            ? String(model.dropFirst("APPLE SSD ".count)) : model
        smartTitleLabel.setText(shortModel.isEmpty
            ? "SMART · Internal SSD"
            : "SMART · \(shortModel.count > 20 ? String(shortModel.prefix(19)) + "…" : shortModel)")
        smartTitleLabel.setAccessibilityLabelIfChanged(model.isEmpty
            ? "SMART, internal SSD"
            : "SMART, internal SSD, \(model)")
        smartTitleLabel.setAccessibilityHelpIfChanged(model.isEmpty
            ? "SMART is bound to the internal SSD only"
            : "Internal SSD · \(model)")
        if m.hasSmart {
            smartStatusLabel.setAccessibilityHelpIfChanged(nil)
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
            smartTempLabel.setText(m.smartTempAvailable
                ? "\(m.smartTempC) °C" : "--")
            smartWearLabel.setText("\(m.smartWearRemainingPercent)% · \(m.smartPercentageUsed)% used")
            smartSpareLabel.setText("\(m.smartAvailableSparePercent)% · threshold \(m.smartAvailableSpareThresholdPercent)%")
            smartMediaLabel.setText("\(m.smartMediaErrors)")
            smartCyclesLabel.setText("\(m.smartPowerCycles)")
            smartHoursLabel.setText("\(m.smartPowerOnHours) h")
        } else {
            // Proven search/read distinction from the sampler, not a
            // generic Unavailable: no internal candidate, ambiguous
            // internal drives, search failure, or SMART read failure.
            smartStatusLabel.setText(smartUnavailableLabel(m.smartUnavailableReason))
            smartStatusLabel.setAccessibilityHelpIfChanged("SMART is bound to the internal SSD only")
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
