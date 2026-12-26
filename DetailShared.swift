import AppKit

// MARK: - Detail page navigation

enum DetailPage: Equatable {
    case overview
    case cpu
    case memory
    case network
    case disk
    case power

    var title: String {
        switch self {
        case .overview: return "MiniMonitor"
        case .cpu:      return "CPU"
        case .memory:   return "Memory"
        case .network:  return "Network"
        case .disk:     return "Storage"
        case .power:    return "Thermal & Power"
        }
    }
}

// MARK: - Shared detail card & key-value builders

final class BadgePillView: NSView {
    private var accessibilityObserver: NSObjectProtocol?
    let label: NSTextField
    var pillColor: NSColor = NSColor.labelColor.withAlphaComponent(Theme.pillRestingAlpha) {
        didSet { updateColors() }
    }

    init(text: String, fontSize: CGFloat = 9.5, textColor: NSColor = Theme.secondaryText) {
        // One badge token: same radius/padding family as the copy
        // rows and header/footer buttons.
        label = makeLabel(text, font: .systemFont(ofSize: fontSize, weight: .medium), color: textColor)
        label.translatesAutoresizingMaskIntoConstraints = false
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Theme.pillCornerRadius
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
        ])
        updateColors()
        accessibilityObserver = NSWorkspace.shared.notificationCenter
            .addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                         object: nil, queue: .main) { [weak self] _ in
                self?.updateColors()
            }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter
                .removeObserver(accessibilityObserver)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = pillColor.cgColor
            layer?.borderWidth = Theme.increaseContrast ? 1 : 0
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.40).cgColor
        }
    }
}

func makeDetailDivider(width: CGFloat) -> HairlineView {
    let line = HairlineView()
    line.constrain(width: width, height: 1)
    return line
}

func makeKeyValueRow(key: String, value: String, width: CGFloat)
    -> (NSStackView, NSTextField) {
    let keyLabel = makeLabel(
        key, font: .systemFont(ofSize: 11.5),
        color: Theme.secondaryText)
    let valLabel = makeLabel(
        value,
        font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
    valLabel.alignment = .right
    let row = makeRow([keyLabel, NSView(), valLabel], width: width)
    return (row, valLabel)
}
