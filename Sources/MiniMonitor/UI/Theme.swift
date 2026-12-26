import AppKit

// MARK: - Adaptive dark & light palette

enum Theme {
    /// Verified AppKit accessibility display options. These are read at
    /// draw/refresh time; Dashboard also observes
    /// `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`
    /// while the popover is open and forces a redraw.
    static var increaseContrast: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
    static var differentiateWithoutColor: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    }
    /// Alpha for hairlines/gridlines/tracks: normal design unchanged,
    /// stronger only when the user asked macOS for increased contrast.
    static func contrastAlpha(normal: CGFloat, increased: CGFloat) -> CGFloat {
        increaseContrast ? increased : normal
    }

    static let cpu = adaptive(dark: (0.29, 0.56, 0.99), light: (0.14, 0.42, 0.88))     // Azure Blue
    static let memory = adaptive(dark: (0.76, 0.30, 0.94), light: (0.58, 0.16, 0.80))  // Vivid Purple
    static let network = adaptive(dark: (0.32, 0.82, 0.93), light: (0.04, 0.56, 0.69)) // Cyan
    /// Storage identity is a saturated teal: alive beside the other
    /// identity colors, distinct from Network cyan, good green, CPU azure,
    /// and Memory purple. Amber/red stay reserved for warning states.
    static let storage = adaptive(dark: (0.24, 0.84, 0.71), light: (0.02, 0.52, 0.46)) // Teal
    static let good = adaptive(dark: (0.34, 0.82, 0.45), light: (0.11, 0.60, 0.25))    // Green (Nominal)
    static let warn = adaptive(dark: (0.98, 0.78, 0.20), light: (0.85, 0.54, 0.02))    // Yellow/Amber (Fair)
    static let serious = adaptive(dark: (0.98, 0.54, 0.22), light: (0.88, 0.36, 0.04))   // Orange (Serious)
    static let hot = adaptive(dark: (0.96, 0.38, 0.40), light: (0.84, 0.15, 0.18))     // Red (Critical)
    // Shared pill geometry: badges, copy rows, and header/footer
    // buttons all use one radius and resting/hover alpha ladder.
    static let pillCornerRadius: CGFloat = 6
    static let pillRestingAlpha: CGFloat = 0.06
    static let pillHoverAlpha: CGFloat = 0.14

    /// Disk usage bar color, shared by the overview and the Disk detail
    /// page so both use the same thresholds and normal-state color.
    static func diskUsageColor(percent: Double) -> NSColor {
        percent >= 90 ? hot : percent >= 75 ? warn : storage
    }

    /// Power accent from Apple's official thermal state, never from wattage.
    static func powerColor(
        available: Bool,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) -> NSColor {
        color(for: thermalAccent(available: available,
                                 thermalRawValue: thermalState.rawValue))
    }

    /// Per-point Power history color: thermal state when sampled.
    static func powerHistoryColor(thermalRawValue: Int32) -> NSColor {
        color(for: thermalAccent(available: thermalRawValue >= 0,
                                 thermalRawValue: Int(thermalRawValue)))
    }

    private static func color(for accent: ThermalAccent) -> NSColor {
        switch accent {
        case .warn: return warn
        case .serious: return serious
        case .hot: return hot
        case .secondaryNeutral: return secondaryText
        case .neutral: return .labelColor
        }
    }

    /// Thermal state indicator color (green / yellow / orange / red).
    static func thermalIndicatorColor(rawValue: Int) -> NSColor {
        switch thermalIconLevel(rawValue: rawValue) {
        case .nominal:  return good
        case .fair: return warn
        case .serious:    return serious
        case .critical: return hot
        case .unknown:  return secondaryText
        }
    }

    // A smaller icon needs legible color against either menu-bar appearance,
    // especially over the active highlight pill and when Increase Contrast is enabled.
    private static let menuBarGreen = adaptive(dark: (0.36, 0.86, 0.48), light: (0.07, 0.50, 0.19))
    private static let iconGreen = adaptive(dark: (0.50, 0.95, 0.58), light: (0.10, 0.43, 0.17))
    private static let iconAmber = adaptive(dark: (1.0, 0.87, 0.35), light: (0.55, 0.35, 0.02))
    private static let iconOrange = adaptive(dark: (1.0, 0.66, 0.36), light: (0.65, 0.27, 0.02))
    private static let iconRed = adaptive(dark: (1.0, 0.50, 0.53), light: (0.70, 0.08, 0.13))

    static func menuBarThermalIndicatorColor(rawValue: Int, increasedContrast: Bool) -> NSColor {
        guard increasedContrast else {
            return thermalIconLevel(rawValue: rawValue) == .nominal
                ? menuBarGreen
                : thermalIndicatorColor(rawValue: rawValue)
        }
        switch thermalIconLevel(rawValue: rawValue) {
        case .nominal: return iconGreen
        case .fair: return iconAmber
        case .serious: return iconOrange
        case .critical: return iconRed
        case .unknown: return .labelColor
        }
    }

    /// Human-readable label and accent color for macOS thermal state.
    static func thermalStatus(
        _ state: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    ) -> (label: String, color: NSColor) {
        let label = mm_thermal_state_label(Int32(state.rawValue))
            .map { String(cString: $0) } ?? "Unknown"
        return (label, thermalIndicatorColor(rawValue: state.rawValue))
    }

    /// Secondary text with clear hierarchy below primary labels. Under
    /// Increase Contrast it moves much closer to the primary label color;
    /// the dynamic provider re-reads the workspace option when AppKit
    /// resolves the color for drawing.
    static let secondaryText = NSColor(name: nil) { appearance in
        let increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: increased ? 0.90 : 0.68)
            : NSColor(white: 0.0, alpha: increased ? 0.84 : 0.58)
    }

    /// Third level for muted empty-state and secondary hints (such as
    /// `topProcEmptyLabel`). Clearly dimmer than secondaryText so primary
    /// values stay prominent, but still lifted under Increase Contrast.
    static let tertiaryText = NSColor(name: nil) { appearance in
        let increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: increased ? 0.78 : 0.52)
            : NSColor(white: 0.0, alpha: increased ? 0.72 : 0.55)
    }

    private static func adaptive(dark: (CGFloat, CGFloat, CGFloat),
                                 light: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        let darkColor = NSColor(srgbRed: dark.0, green: dark.1, blue: dark.2, alpha: 1)
        let lightColor = NSColor(srgbRed: light.0, green: light.1, blue: light.2, alpha: 1)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColor : lightColor
        }
    }
}

// MARK: - Diff-guarded setters (no redundant redraws)

extension NSTextField {
    func setText(_ text: String) {
        if stringValue != text { stringValue = text }
    }

    func setColor(_ color: NSColor) {
        if textColor !== color { textColor = color }
    }
}

extension NSView {
    /// Diff-guarded accessibility help. This replaces the old
    /// tooltip helper: no view inside the popover may carry a
    /// tooltip, because hovering a tooltip-bearing popover element
    /// shifted the focus window on Khan's Mac (hover highlight,
    /// tracking areas, and pointing-hand cursor without a tooltip
    /// did not). Context that used to live in popover tooltips
    /// lives in accessibility help/value instead. The menu-bar
    /// status item tooltip is the one exception, per Khan's
    /// observation that only popover tooltips shift focus. Do not
    /// add a tooltip inside the popover without re-testing hover
    /// focus on Khan's Mac. No class overrides
    /// `accessibilityHelp()`/`setAccessibilityHelp(_:)` and this
    /// helper is the only writer, so comparing against the getter
    /// is the diff guard; per-class help caches are unnecessary
    /// (and a same-named class method cannot override this
    /// non-`@objc` extension method).
    func setAccessibilityHelpIfChanged(_ help: String?) {
        if accessibilityHelp() != help { setAccessibilityHelp(help) }
    }

    func setAccessibilityLabelIfChanged(_ label: String) {
        if accessibilityLabel() != label { setAccessibilityLabel(label) }
    }

    /// Diff-guarded accessibility value, same getter-based pattern
    /// as label/help above. Every value written in the app is a
    /// String and no class overrides
    /// `accessibilityValue()`/`setAccessibilityValue(_:)`, so the
    /// read-back comparison is the guard (the Thermal rows already
    /// relied on it); per-class value caches are unnecessary, and
    /// a same-named class method cannot override this non-`@objc`
    /// extension method. The status-item button keeps its own
    /// cache in AppDelegate: NSButton read-back is unproven.
    func setAccessibilityValueIfChanged(_ value: String) {
        if accessibilityValue() as? String != value {
            setAccessibilityValue(value)
        }
    }
}

extension NSImageView {
    func setTint(_ color: NSColor) {
        if contentTintColor !== color { contentTintColor = color }
    }
}

// MARK: - SF Symbol helpers

enum Symbol {
    static func image(name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return nil
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        return image.withSymbolConfiguration(configuration)
    }

    static func iconView(name: String, color: NSColor, size: CGFloat) -> NSImageView {
        let imageView = NSImageView()
        imageView.image = image(name: name, size: size, weight: .medium)
        imageView.contentTintColor = color
        imageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: size + 4),
            imageView.heightAnchor.constraint(equalToConstant: size + 4),
        ])
        return imageView
    }
}

// MARK: - Small view builders

/// One section-title token for every detail page (Memory, Local
/// IPv4, Live activity, SMART, Thermal State).
func makeSectionTitle(_ text: String) -> NSTextField {
    makeLabel(text, font: .systemFont(ofSize: 11, weight: .semibold),
              color: Theme.secondaryText)
}

func makeLabel(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = font
    label.textColor = color
    return label
}

func makeStack(_ views: [NSView],
               orientation: NSUserInterfaceLayoutOrientation,
               alignment: NSLayoutConstraint.Attribute,
               spacing: CGFloat) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = orientation
    stack.alignment = alignment
    stack.spacing = spacing
    return stack
}

/// A horizontal row pinned to the dashboard's inner width, with a spacer
/// pushing the trailing content to the right edge.
func makeRow(_ views: [NSView], width: CGFloat, spacing: CGFloat = 0) -> NSStackView {
    let row = makeStack(views, orientation: .horizontal, alignment: .centerY, spacing: spacing)
    row.translatesAutoresizingMaskIntoConstraints = false
    row.widthAnchor.constraint(equalToConstant: width).isActive = true
    return row
}

// MARK: - Layout helpers

extension NSView {
    /// Pin all four edges to `other` (the detail pages' full-bleed stack).
    func pinToEdges(of other: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: other.topAnchor),
            leadingAnchor.constraint(equalTo: other.leadingAnchor),
            trailingAnchor.constraint(equalTo: other.trailingAnchor),
            bottomAnchor.constraint(equalTo: other.bottomAnchor),
        ])
    }

    /// Fixed width and/or height for charts and bars inside a stack.
    func constrain(width: CGFloat? = nil, height: CGFloat? = nil) {
        translatesAutoresizingMaskIntoConstraints = false
        if let width {
            widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        if let height {
            heightAnchor.constraint(equalToConstant: height).isActive = true
        }
    }
}
