import AppKit

// MARK: - Top 10 Memory Processes sub-page (physical footprint, on-demand)

final class MemoryProcessesDetailView: NSView {
    private let rows: [(row: NSStackView, name: NSTextField, value: NSTextField)]
    private let emptyLabel: NSTextField

    init(width: CGFloat) {
        let titleLabel = makeSectionTitle("Top 10 Processes")
        let unitLabel = makeLabel("Memory",
                                  font: .systemFont(ofSize: 10.5),
                                  color: Theme.secondaryText)
        unitLabel.setAccessibilityLabel("Physical memory footprint, matching Activity Monitor")
        let headerRow = makeRow([titleLabel, NSView(), unitLabel], width: width)

        emptyLabel = makeLabel("Sampling processes…",
                               font: .systemFont(ofSize: 11),
                               color: Theme.tertiaryText)

        var builtRows: [(row: NSStackView, name: NSTextField, value: NSTextField)] = []
        for _ in 0..<Int(MM_MAX_TOP_MEM_PROCESSES) {
            let nameLbl = makeLabel("", font: .systemFont(ofSize: 11), color: .labelColor)
            nameLbl.usesSingleLineMode = true
            nameLbl.lineBreakMode = .byTruncatingTail
            nameLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let valueLbl = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                                     color: Theme.secondaryText)
            valueLbl.alignment = .right
            valueLbl.setContentHuggingPriority(.required, for: .horizontal)
            valueLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = makeRow([nameLbl, NSView(), valueLbl], width: width, spacing: 6)
            row.isHidden = true
            builtRows.append((row, nameLbl, valueLbl))
        }
        rows = builtRows

        let footnote = makeLabel("Grouped by app \u{00B7} physical footprint",
                                 font: .systemFont(ofSize: 10.5),
                                 color: Theme.tertiaryText)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        var views: [NSView] = [headerRow, makeDetailDivider(width: width), emptyLabel]
        views.append(contentsOf: rows.map { $0.row })
        views.append(makeDetailDivider(width: width))
        views.append(footnote)

        let stack = makeStack(views, orientation: .vertical, alignment: .leading, spacing: 3.5)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        let procs = m.topMemProcessList
        if !m.topMemProcessesAvailable {
            emptyLabel.setText("Sampling processes…")
            emptyLabel.setAccessibilityHelpIfChanged(
                "Waiting for a process memory sample, or process counters could not be read")
            emptyLabel.isHidden = false
            for entry in rows { entry.row.isHidden = true }
        } else if procs.isEmpty {
            emptyLabel.setText("No readable processes")
            emptyLabel.setAccessibilityHelpIfChanged(nil)
            emptyLabel.isHidden = false
            for entry in rows { entry.row.isHidden = true }
        } else {
            emptyLabel.isHidden = true
            for (idx, entry) in rows.enumerated() {
                if idx < procs.count {
                    let proc = procs[idx]
                    entry.name.setText(memoryProcessGroupTitle(name: proc.name, processCount: proc.processCount))
                    entry.value.setText(memoryAmountText(Double(proc.footprintBytes) / 1_073_741_824.0))
                    entry.row.isHidden = false
                } else {
                    entry.row.isHidden = true
                }
            }
        }
    }
}
