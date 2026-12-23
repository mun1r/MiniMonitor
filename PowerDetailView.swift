import AppKit

/// One-line Thermal row on the exact SoC-breakdown grid: 11.5pt
/// secondary name, 11.5pt medium tabular value right-aligned in the
/// watt column, and the parent stack's 4.5pt row rhythm. The only
/// addition is a small dim context column starting at x=64pt
/// (56pt name column + 8pt gap) for median/peak, PMU2, fallback
/// source, or unavailable reason — visible text, never tooltip-only.
/// Children are not separate accessibility elements so VoiceOver
/// reads one row once, under the sensor's full name.
private func makeThermalRow(key: String, fullKey: String, width: CGFloat)
    -> (NSStackView, NSTextField, NSTextField) {
    let keyLabel = makeLabel(
        key, font: .systemFont(ofSize: 11.5),
        color: Theme.secondaryText)
    keyLabel.constrain(width: 56)
    let detailLabel = makeLabel(
        "unavailable",
        font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
        color: Theme.tertiaryText)
    detailLabel.lineBreakMode = .byTruncatingTail
    detailLabel.setContentCompressionResistancePriority(
        .defaultLow, for: .horizontal)
    let valLabel = makeLabel(
        "-- °C",
        font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
    valLabel.alignment = .right
    valLabel.setContentHuggingPriority(.required, for: .horizontal)
    valLabel.setContentCompressionResistancePriority(
        .required, for: .horizontal)
    let row = makeRow([keyLabel, detailLabel, NSView(), valLabel],
                      width: width, spacing: 8)
    keyLabel.setAccessibilityElement(false)
    valLabel.setAccessibilityElement(false)
    detailLabel.setAccessibilityElement(false)
    row.setAccessibilityElement(true)
    row.setAccessibilityRole(.staticText)
    row.setAccessibilityLabel(fullKey)
    row.setAccessibilityValue("-- °C, unavailable")
    return (row, valLabel, detailLabel)
}

// MARK: - 4. Power detail view (System power chart, SoC breakdown, Adapter, Fan)

final class PowerDetailView: NSView {
    private let systemIcon: NSImageView
    private let systemTitleLabel: NSTextField
    private let historyLabel: NSTextField
    private let systemValueLabel: NSTextField
    private let powerChart: SparklineView
    private let breakdownTitleLabel: NSTextField
    private let socTotalLabel: NSTextField
    private let cpuPowerLabel: NSTextField
    private let gpuPowerLabel: NSTextField
    private let anePowerLabel: NSTextField
    private let dramPowerLabel: NSTextField
    private let otherPowerLabel: NSTextField
    private let adapterIcon: NSImageView
    private let adapterSublabel: NSTextField
    private let adapterValueLabel: NSTextField
    private let pTempRow: NSStackView
    private let pTempLabel: NSTextField
    private let pTempDetailLabel: NSTextField
    private let eTempRow: NSStackView
    private let eTempLabel: NSTextField
    private let eTempDetailLabel: NSTextField
    private let gpuTempRow: NSStackView
    private let gpuTempLabel: NSTextField
    private let gpuTempDetailLabel: NSTextField
    private let socTempRow: NSStackView
    private let socTempLabel: NSTextField
    private let socTempDetailLabel: NSTextField
    private let ssdTempRow: NSStackView
    private let ssdTempLabel: NSTextField
    private let ssdTempDetailLabel: NSTextField
    private let fanValueLabel: NSTextField
    private let thermalValueLabel: NSTextField
    /// Last thermal-state sequence and its mapped chart colors.
    /// Power points land every 5-6 s while this page updates on
    /// the 2 s tick, so most updates reuse the same colors array
    /// instead of remapping 60 states. The colors themselves are
    /// Theme's shared dynamic NSColors, so appearance changes
    /// still resolve correctly at draw time.
    private var cachedThermalStates: [Int32] = []
    private var cachedPointColors: [NSColor] = []

    init(width: CGFloat) {
        systemIcon = Symbol.iconView(name: "bolt.fill", color: Theme.secondaryText, size: 14)
        systemTitleLabel = makeLabel("Power", font: .systemFont(ofSize: 13.5, weight: .semibold))
        historyLabel = makeLabel("History \u{00B7} unavailable",
                                 font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        systemValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 14.5, weight: .bold))
        systemValueLabel.alignment = .right

        powerChart = SparklineView()
        powerChart.lineColor = Theme.secondaryText
        powerChart.autoScale = true
        powerChart.autoScaleFloor = 5.0
        powerChart.showScaleLabel = true
        powerChart.scaleLabelFormatter = { format("%.1f W", $0) }
        // Power points land on the 5-6 s power cadence (~5-6 min span),
        // shown in the same top-right chart slot as every other detail chart.
        powerChart.spanLabel = "~5\u{2013}6m"
        powerChart.setAccessibilityLabel("Power history")
        powerChart.accessibilityValueFormatter = { format("%.1f W", $0) }
        breakdownTitleLabel = makeSectionTitle("SoC breakdown")

        let (socRow, socLbl) = makeKeyValueRow(key: "SoC package", value: "-- W", width: width)
        let (cpuRow, cpuLbl) = makeKeyValueRow(key: "CPU", value: "-- W", width: width)
        let (gpuRow, gpuLbl) = makeKeyValueRow(key: "GPU", value: "-- W", width: width)
        let (aneRow, aneLbl) = makeKeyValueRow(key: "ANE", value: "-- W", width: width)
        let (dramRow, dramLbl) = makeKeyValueRow(key: "DRAM", value: "-- W", width: width)
        // Package minus the named rails: DCS/media/fabric and other
        // unlisted SoC blocks. Named honestly instead of leaving
        // the package total unexplained beside its components.
        let (otherRow, otherLbl) = makeKeyValueRow(key: "Other SoC", value: "-- W", width: width)
        otherRow.setAccessibilityHelp("Package power outside CPU/GPU/ANE/DRAM (DCS, media, fabric, and other unlisted SoC blocks)")
        socTotalLabel = socLbl
        cpuPowerLabel = cpuLbl
        gpuPowerLabel = gpuLbl
        anePowerLabel = aneLbl
        dramPowerLabel = dramLbl
        otherPowerLabel = otherLbl

        adapterIcon = Symbol.iconView(name: "powerplug.fill", color: Theme.secondaryText, size: 13.5)
        adapterSublabel = makeLabel("Power unavailable",
                                    font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        adapterValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        adapterValueLabel.alignment = .right

        let thermalTitle = makeSectionTitle("Thermal")
        let (pRow, pLbl, pDetail) = makeThermalRow(
            key: "CPU P", fullKey: "CPU P hotspot", width: width)
        let (eRow, eLbl, eDetail) = makeThermalRow(
            key: "CPU E", fullKey: "CPU E hotspot", width: width)
        let (gRow, gLbl, gDetail) = makeThermalRow(
            key: "GPU", fullKey: "GPU hotspot", width: width)
        let (sRow, sLbl, sDetail) = makeThermalRow(
            key: "SoC die", fullKey: "SoC / PMU die", width: width)
        let (ssdRow, ssdLbl, ssdDetail) = makeThermalRow(
            key: "SSD", fullKey: "SSD", width: width)
        // Averaging windows named once, left-aligned with the Thermal rows.
        let thermalFootnote = makeLabel(
            "Hotspot avg \u{00B7} P 10s \u{00B7} E/GPU 5s",
            font: .systemFont(ofSize: 10), color: Theme.tertiaryText)
        thermalFootnote.setAccessibilityElement(false)
        pTempRow = pRow
        pTempLabel = pLbl
        pTempDetailLabel = pDetail
        eTempRow = eRow
        eTempLabel = eLbl
        eTempDetailLabel = eDetail
        gpuTempRow = gRow
        gpuTempLabel = gLbl
        gpuTempDetailLabel = gDetail
        socTempRow = sRow
        socTempLabel = sLbl
        socTempDetailLabel = sDetail
        ssdTempRow = ssdRow
        ssdTempLabel = ssdLbl
        ssdTempDetailLabel = ssdDetail

        let (fanRow, fanLbl) = makeKeyValueRow(key: "Fan", value: "-- RPM",
                                               width: width)
        let (thermRow, thermLbl) = makeKeyValueRow(key: "Thermal pressure",
                                                   value: "Unknown",
                                                   width: width)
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

        powerChart.constrain(width: width, height: 50)

        let adapterLeft = makeStack(
            [adapterIcon,
             makeStack([makeLabel("Adapter", font: .systemFont(ofSize: 12.5, weight: .medium)),
                        adapterSublabel],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 7)
        let adapterRow = makeRow([adapterLeft, NSView(), adapterValueLabel], width: width)

        // One stack, one 4.5pt rhythm: Thermal rows, footnote, Fan,
        // and Thermal pressure align with SoC breakdown exactly.
        let stack = makeStack(
            [sysHeader, powerChart, makeDetailDivider(width: width),
             breakdownTitleLabel, socRow, cpuRow, gpuRow, aneRow, dramRow, otherRow,
             makeDetailDivider(width: width), adapterRow,
             makeDetailDivider(width: width),
             thermalTitle, pRow, eRow, gRow, sRow, ssdRow,
             thermalFootnote, fanRow, thermRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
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
        let thermalState = ProcessInfo.processInfo.thermalState
        let powerAccent = Theme.powerColor(available: power.available,
                                           thermalState: thermalState)
        systemTitleLabel.setText(power.label)
        systemValueLabel.setText(power.available
            ? format("%.1f W", power.watts) : "-- W")
        systemIcon.setTint(powerAccent)
        powerChart.lineColor = powerAccent
        systemValueLabel.setAccessibilityHelpIfChanged(power.available ? nil
            : "SMC System and SoC package readings unavailable")
        // Span lives in the chart's top-right label; the subtitle
        // only names the locked source (no duplicated ~5-6 min).
        historyLabel.setText(powerHistoryVisibleLabel(m.powerHistoryLabel))
        let powerChartLabel = m.powerHistoryLabel
            + ", color shows thermal pressure "
            + "when each point was sampled, currently "
            + Theme.thermalStatus(thermalState).label
        powerChart.setAccessibilityLabelIfChanged(powerChartLabel)
        let thermalStates = m.powerThermalStates
        if thermalStates != cachedThermalStates {
            cachedThermalStates = thermalStates
            cachedPointColors = thermalStates.map {
                Theme.powerHistoryColor(thermalRawValue: $0)
            }
        }
        powerChart.update(values: m.powerPoints,
                          pointColors: cachedPointColors)

        breakdownTitleLabel.setText(m.hasSoCBreakdown
            ? "SoC breakdown"
            : m.hasSoCPackagePower
                ? "SoC breakdown · partial"
                : "SoC breakdown · unavailable")
        breakdownTitleLabel.setAccessibilityHelpIfChanged(m.hasSoCBreakdown ? nil
            : "Missing components are unavailable, never shown as 0 W")
        socTotalLabel.setText(m.hasSoCPackagePower
            ? format("%.2f W", m.socPackagePowerW) : "-- W")
        cpuPowerLabel.setText(m.hasCPUPower
            ? format("%.2f W", m.cpuPowerW) : "-- W")
        gpuPowerLabel.setText(m.hasGPUPower
            ? format("%.2f W", m.gpuPowerW) : "-- W")
        anePowerLabel.setText(m.hasANEPower
            ? format("%.2f W", m.anePowerW) : "-- W")
        dramPowerLabel.setText(m.hasDRAMPower
            ? format("%.2f W", m.dramPowerW) : "-- W")
        let otherW = m.hasSoCBreakdown
            ? socOtherPowerW(packageW: m.socPackagePowerW,
                             cpuW: m.cpuPowerW, gpuW: m.gpuPowerW,
                             aneW: m.anePowerW, dramW: m.dramPowerW)
            : nil
        otherPowerLabel.setText(otherW.map { format("%.2f W", $0) } ?? "-- W")

        adapterSublabel.setText(m.adapterPowerLabel)
        adapterValueLabel.setAccessibilityHelpIfChanged(m.hasAdapterPower ? nil
            : "No positive adapter reading; plug state unknown")
        adapterIcon.setTint(Theme.secondaryText)
        if m.hasAdapterPower {
            adapterValueLabel.setText(format("%.1f W", m.adapterPowerW))
        } else {
            adapterValueLabel.setText("-- W")
        }

        // Honest one-line temperature rows: smoothed cluster
        // hotspots, SoC/PMU die median, SSD median. The visible
        // middle column names median/peak, PMU2, fallback source, or
        // proven unavailability reason; the accessibility value spells
        // out the averaging window and full source, and the
        // accessibility help only defines terms.
        func setThermalRow(_ row: NSStackView, _ valueLabel: NSTextField,
                           _ detailLabel: NSTextField, value: String,
                           detail: ThermalDetailText,
                           definition: String) {
            valueLabel.setText(value)
            detailLabel.setText(detail.visible)
            detailLabel.setAccessibilityHelpIfChanged(detail.spoken)
            let spokenValue = "\(value), \(detail.spoken)"
            row.setAccessibilityValueIfChanged(spokenValue)
            row.setAccessibilityHelpIfChanged(definition)
        }
        func hotspotDetail(_ reading: MMTempReading,
                           _ representative: MMTempReading,
                           averageSeconds: Int, fallbackText: String,
                           lastText: String) -> ThermalDetailText {
            hotspotThermalDetail(
                available: reading.available,
                sourceRawValue: reading.source,
                validCount: reading.validCount,
                expectedCount: reading.expectedCount,
                averageSeconds: averageSeconds,
                representativeAvailable: representative.available,
                representativeCelsius: representative.celsius,
                rawCelsius: reading.rawCelsius,
                fallbackText: fallbackText, lastText: lastText)
        }
        setThermalRow(
            pTempRow, pTempLabel, pTempDetailLabel,
            value: m.pCoreHotspot.tempText,
            detail: hotspotDetail(m.pCoreHotspot, m.pCoreRepresentative,
                                  averageSeconds: 10,
                                  fallbackText: "TCMz fallback",
                                  lastText: "middle-tier median"),
            definition: "Headline is the 10-second trailing average of "
                + "the P hotspot tier; med is the representative-tier "
                + "median and peak the current raw (unsmoothed) maximum.")
        setThermalRow(
            eTempRow, eTempLabel, eTempDetailLabel,
            value: m.eCoreHotspot.tempText,
            detail: hotspotDetail(m.eCoreHotspot, m.eCoreRepresentative,
                                  averageSeconds: 5,
                                  fallbackText: "middle-tier median",
                                  lastText: "representative median"),
            definition: "Headline is the 5-second trailing average of "
                + "the E hotspot tier; med is the representative-tier "
                + "median and peak the current raw (unsmoothed) maximum.")
        setThermalRow(
            gpuTempRow, gpuTempLabel, gpuTempDetailLabel,
            value: m.gpuHotspot.tempText,
            detail: hotspotDetail(m.gpuHotspot, m.gpuRepresentative,
                                  averageSeconds: 5,
                                  fallbackText: "representative median",
                                  lastText: "representative median"),
            definition: "Headline is the 5-second trailing average of "
                + "the GPU hotspot tier; med is the representative-tier "
                + "median and peak the current raw (unsmoothed) maximum.")
        setThermalRow(
            socTempRow, socTempLabel, socTempDetailLabel,
            value: m.socDie.tempText,
            detail: socThermalDetail(
                available: m.socDie.available,
                sourceRawValue: m.socDie.source,
                validCount: m.socDie.validCount,
                expectedCount: m.socDie.expectedCount,
                pmu2Available: m.pmu2Die.available,
                pmu2SourceRawValue: m.pmu2Die.source,
                pmu2Celsius: m.pmu2Die.celsius),
            definition: "Median of IOHID PMU tdie sensors (SMC TPD "
                + "median as fallback). PMU2 is a separate die family, "
                + "never mixed into the headline.")
        setThermalRow(
            ssdTempRow, ssdTempLabel, ssdTempDetailLabel,
            value: m.ssdTemp.tempText,
            detail: ssdThermalDetail(
                available: m.ssdTemp.available,
                sourceRawValue: m.ssdTemp.source,
                validCount: m.ssdTemp.validCount,
                expectedCount: m.ssdTemp.expectedCount),
            definition: "Median of the NAND sensor and SMC TH* sensors; "
                + "TH0p alone, then NAND alone, are labeled fallbacks.")

        if m.hasFan {
            fanValueLabel.setText(m.fanMaxRPM > 0
                                  ? format("%.0f / %.0f RPM", m.fanRPM, m.fanMaxRPM)
                                  : format("%.0f RPM", m.fanRPM))
            fanValueLabel.setAccessibilityHelpIfChanged(nil)
        } else {
            fanValueLabel.setText("-- RPM")
            fanValueLabel.setAccessibilityHelpIfChanged("Fan reading unavailable")
        }

        let thermal = Theme.thermalStatus(thermalState)
        thermalValueLabel.setText(thermal.label)
        thermalValueLabel.setColor(thermal.color)
    }
}
