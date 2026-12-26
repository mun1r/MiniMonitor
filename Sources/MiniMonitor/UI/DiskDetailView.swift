import AppKit

// MARK: - 3. Disk detail view (Usage + purgeable, Live I/O + session, SMART status, External Volumes)

final class DiskDetailView: NSView {
    var onLayoutChanged: (() -> Void)?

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

    private let smartStatusRow: NSStackView
    private let smartStatusKeyLabel: NSTextField
    private let smartStatusLabel: NSTextField
    private let smartMediaRow: NSStackView
    private let smartMediaLabel: NSTextField
    private let smartWearRow: NSStackView
    private let smartWearLabel: NSTextField
    private let smartSpareRow: NSStackView
    private let smartSpareLabel: NSTextField

    private let externalEmptyLabel: NSTextField
    private let externalRows: [(row: NSStackView, name: NSTextField, value: NSTextField)]
    private var lastShowingSmartDetails = false
    private var lastExternalCount = 0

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

        let statusKey = makeLabel("SMART Status", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText)
        statusKey.setContentHuggingPriority(.required, for: .horizontal)
        statusKey.setContentCompressionResistancePriority(.required, for: .horizontal)
        let statusLbl = makeLabel("--", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        statusLbl.alignment = .right
        smartStatusRow = makeRow([statusKey, NSView(), statusLbl], width: width, spacing: 6)
        smartStatusKeyLabel = statusKey
        smartStatusLabel = statusLbl

        let (mediaRow, mediaLbl) = makeKeyValueRow(key: "Media Errors", value: "--", width: width)
        let (wearRow, wearLbl) = makeKeyValueRow(key: "Wear Remaining", value: "--", width: width)
        let (spareRow, spareLbl) = makeKeyValueRow(key: "Available Spare", value: "--", width: width)
        mediaRow.isHidden = true
        wearRow.isHidden = true
        spareRow.isHidden = true
        smartMediaRow = mediaRow
        smartMediaLabel = mediaLbl
        smartWearRow = wearRow
        smartWearLabel = wearLbl
        smartSpareRow = spareRow
        smartSpareLabel = spareLbl

        let externalTitle = makeSectionTitle("External Volumes")
        externalEmptyLabel = makeLabel("None connected",
                                       font: .systemFont(ofSize: 11),
                                       color: Theme.tertiaryText)
        var extRows: [(row: NSStackView, name: NSTextField, value: NSTextField)] = []
        for _ in 0..<Int(MM_MAX_EXTERNAL_VOLUMES) {
            let icon = Symbol.iconView(name: "externaldrive", color: Theme.secondaryText, size: 12)
            let nameLbl = makeLabel("", font: .systemFont(ofSize: 11.5), color: .labelColor)
            nameLbl.usesSingleLineMode = true
            nameLbl.lineBreakMode = .byTruncatingTail
            nameLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let valLbl = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                                   color: Theme.secondaryText)
            valLbl.alignment = .right
            valLbl.setContentHuggingPriority(.required, for: .horizontal)
            valLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            let left = makeStack([icon, nameLbl], orientation: .horizontal, alignment: .centerY, spacing: 6)
            let row = makeRow([left, NSView(), valLbl], width: width, spacing: 6)
            icon.setAccessibilityElement(false)
            nameLbl.setAccessibilityElement(false)
            valLbl.setAccessibilityElement(false)
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.staticText)
            row.isHidden = true
            extRows.append((row, nameLbl, valLbl))
        }
        externalRows = extRows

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

        var externalViews: [NSView] = [externalTitle, externalEmptyLabel]
        externalViews.append(contentsOf: externalRows.map { $0.row })
        let externalStack = makeStack(externalViews, orientation: .vertical, alignment: .leading, spacing: 3.5)

        let stack = makeStack(
            [volHeader, usageBar, pctRow, subRow, makeDetailDivider(width: width),
             ioTitleLabel, ioRates, ioChart, sessRow, makeDetailDivider(width: width),
             smartStatusRow, smartMediaRow, smartWearRow, smartSpareRow,
             makeDetailDivider(width: width), externalStack],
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

        readRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskReadBps) : "N/A")
        writeRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskWriteBps) : "N/A")
        let ioReason = diskIOUnavailableLabel(m.diskIOUnavailableReason)
        if m.diskIORateAvailable {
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
        smartStatusKeyLabel.setAccessibilityHelpIfChanged(model.isEmpty
            ? "SMART is bound to the internal SSD only"
            : "Internal SSD · \(model)")
        let showSmartDetails = m.hasSmart && (!m.smartStatusOK || m.smartMediaErrors > 0)
        if m.hasSmart {
            smartStatusLabel.setAccessibilityHelpIfChanged(model.isEmpty
                ? "Internal SSD"
                : "Internal SSD · \(model)")
            if m.smartStatusOK {
                smartStatusLabel.setText("Verified")
            } else if m.smartCriticalWarning != 0 {
                smartStatusLabel.setText(format("Warning · critical 0x%02X", UInt32(m.smartCriticalWarning)))
            } else {
                smartStatusLabel.setText("Warning")
            }
            smartStatusLabel.setColor(m.smartStatusOK ? Theme.good : Theme.hot)
            if showSmartDetails {
                smartMediaLabel.setText("\(m.smartMediaErrors)")
                smartWearLabel.setText("\(m.smartWearRemainingPercent)% · \(m.smartPercentageUsed)% used")
                smartSpareLabel.setText("\(m.smartAvailableSparePercent)% · threshold \(m.smartAvailableSpareThresholdPercent)%")
            }
        } else {
            smartStatusLabel.setText(smartUnavailableLabel(m.smartUnavailableReason))
            smartStatusLabel.setAccessibilityHelpIfChanged("SMART is bound to the internal SSD only")
            smartStatusLabel.setColor(Theme.secondaryText)
        }
        smartMediaRow.isHidden = !showSmartDetails
        smartWearRow.isHidden = !showSmartDetails
        smartSpareRow.isHidden = !showSmartDetails

        let volumes = m.externalVolumeList
        externalEmptyLabel.isHidden = !volumes.isEmpty
        for (idx, entry) in externalRows.enumerated() {
            if idx < volumes.count {
                let vol = volumes[idx]
                let avail = compactStorageSizeText(vol.availableGB)
                let total = compactStorageSizeText(vol.totalGB)
                entry.name.setText(vol.name)
                entry.value.setText("\(avail) available")
                entry.row.setAccessibilityValueIfChanged(
                    format("%@, %@ available of %@, %.0f%% used",
                           vol.name, avail, total, vol.usedPercent))
                entry.row.isHidden = false
            } else {
                entry.row.isHidden = true
            }
        }

        if showSmartDetails != lastShowingSmartDetails || volumes.count != lastExternalCount {
            lastShowingSmartDetails = showSmartDetails
            lastExternalCount = volumes.count
            onLayoutChanged?()
        }
    }
}
