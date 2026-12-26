import AppKit

// MARK: - 4. Thermal State & Power detail view

final class PowerDetailView: NSView {
    private let thermalBadge: BadgePillView
    private let thermalExplanationLabel: NSTextField

    private let systemIcon: NSImageView
    private let systemTitleLabel: NSTextField
    private let historyLabel: NSTextField
    private let systemValueLabel: NSTextField
    private let powerChart: SparklineView
    private let adapterIcon: NSImageView
    private let adapterSublabel: NSTextField
    private let adapterValueLabel: NSTextField

    private var cachedThermalStates: [Int32] = []
    private var cachedPointColors: [NSColor] = []

    init(width: CGFloat) {
        let initialState = ProcessInfo.processInfo.thermalState
        let initialThermal = Theme.thermalStatus(initialState)
        thermalBadge = BadgePillView(text: "● \(initialThermal.label)", fontSize: 10.5,
                                    textColor: initialThermal.color)
        thermalBadge.pillColor = initialThermal.color.withAlphaComponent(0.16)
        thermalExplanationLabel = NSTextField(wrappingLabelWithString: thermalStateDescription(initialState.rawValue))
        thermalExplanationLabel.font = .systemFont(ofSize: 11.5)
        thermalExplanationLabel.textColor = Theme.secondaryText
        thermalExplanationLabel.translatesAutoresizingMaskIntoConstraints = false
        thermalExplanationLabel.preferredMaxLayoutWidth = width

        systemIcon = Symbol.iconView(name: "bolt.fill", color: Theme.secondaryText, size: 14)
        systemTitleLabel = makeLabel("Power", font: .systemFont(ofSize: 13, weight: .semibold))
        historyLabel = makeLabel("History \u{00B7} unavailable",
                                 font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        systemValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold))
        systemValueLabel.alignment = .right

        powerChart = SparklineView()
        powerChart.lineColor = Theme.secondaryText
        powerChart.autoScale = true
        powerChart.autoScaleFloor = 5.0
        powerChart.showScaleLabel = true
        powerChart.scaleLabelFormatter = { format("%.1f W", $0) }
        powerChart.spanLabel = "~5\u{2013}6m"
        powerChart.setAccessibilityLabel("Power history")
        powerChart.accessibilityValueFormatter = { format("%.1f W", $0) }

        adapterIcon = Symbol.iconView(name: "powerplug.fill", color: Theme.secondaryText, size: 13.5)
        adapterSublabel = makeLabel("Power unavailable",
                                    font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)
        adapterValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 13, weight: .semibold))
        adapterValueLabel.alignment = .right

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let thermalTitle = makeSectionTitle("Thermal State")
        let thermalHeaderRow = makeRow([thermalTitle, NSView(), thermalBadge], width: width)
        thermalExplanationLabel.widthAnchor.constraint(equalToConstant: width).isActive = true

        let sysText = makeStack([systemTitleLabel, historyLabel],
                                orientation: .vertical, alignment: .leading, spacing: 1)
        let sysLeft = makeStack([systemIcon, sysText],
                                orientation: .horizontal, alignment: .centerY, spacing: 6)
        let sysHeaderRow = makeRow([sysLeft, NSView(), systemValueLabel], width: width)

        powerChart.constrain(width: width, height: 50)

        let adapterTitle = makeLabel("Power Adapter", font: .systemFont(ofSize: 12, weight: .medium))
        let adapterText = makeStack([adapterTitle, adapterSublabel],
                                    orientation: .vertical, alignment: .leading, spacing: 1)
        let adapterLeft = makeStack([adapterIcon, adapterText],
                                    orientation: .horizontal, alignment: .centerY, spacing: 6)
        let adapterRow = makeRow([adapterLeft, NSView(), adapterValueLabel], width: width)

        let stack = makeStack(
            [thermalHeaderRow, thermalExplanationLabel,
             makeDetailDivider(width: width),
             sysHeaderRow, powerChart,
             makeDetailDivider(width: width),
             adapterRow],
            orientation: .vertical, alignment: .leading, spacing: 6)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        let thermalState = ProcessInfo.processInfo.thermalState
        let thermal = Theme.thermalStatus(thermalState)
        thermalBadge.label.setText("● \(thermal.label)")
        thermalBadge.label.setColor(thermal.color)
        thermalBadge.pillColor = thermal.color.withAlphaComponent(0.16)
        thermalExplanationLabel.setText(thermalStateDescription(thermalState.rawValue))

        let power = m.powerPresentation
        let powerColor = Theme.powerColor(available: power.available,
                                          thermalState: thermalState)
        systemIcon.setTint(powerColor)
        systemTitleLabel.setText(power.available ? "\(power.label) Power" : "Power")
        systemValueLabel.setText(power.available ? wattsText(power.watts) : "-- W")
        systemValueLabel.setColor(power.available ? .labelColor : Theme.secondaryText)

        let fullHistoryLabel = m.powerHistoryLabel
        historyLabel.setText(powerHistoryVisibleLabel(fullHistoryLabel))
        powerChart.setAccessibilityLabelIfChanged(fullHistoryLabel)
        let states = m.powerThermalStates
        if states != cachedThermalStates {
            cachedThermalStates = states
            cachedPointColors = states.map { Theme.powerHistoryColor(thermalRawValue: $0) }
        }
        powerChart.lineColor = powerColor
        powerChart.update(values: m.powerPoints, pointColors: cachedPointColors)

        adapterIcon.setTint(m.hasAdapterPower ? .labelColor : Theme.secondaryText)
        adapterSublabel.setText(m.adapterPowerLabel)
        adapterValueLabel.setText(m.hasAdapterPower ? wattsText(m.adapterPowerW) : "-- W")
        adapterValueLabel.setColor(m.hasAdapterPower ? .labelColor : Theme.secondaryText)
    }
}
