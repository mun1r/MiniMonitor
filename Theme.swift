import AppKit

// MARK: - Adaptive dark & light palette

enum Theme {
    static let cpu = adaptive(dark: (0.29, 0.56, 0.99), light: (0.14, 0.42, 0.88))     // Azure Blue
    static let gpu = adaptive(dark: (0.94, 0.34, 0.44), light: (0.84, 0.17, 0.28))     // Coral Red
    static let memory = adaptive(dark: (0.76, 0.30, 0.94), light: (0.58, 0.16, 0.80))  // Vivid Purple
    static let network = adaptive(dark: (0.32, 0.82, 0.93), light: (0.04, 0.56, 0.69)) // Cyan
    static let wifi = adaptive(dark: (0.34, 0.82, 0.45), light: (0.11, 0.60, 0.25))    // Emerald Green
    static let storage = adaptive(dark: (0.96, 0.66, 0.26), light: (0.82, 0.47, 0.04)) // Warm Amber
    static let good = adaptive(dark: (0.34, 0.82, 0.45), light: (0.11, 0.60, 0.25))    // Green
    static let warn = adaptive(dark: (0.98, 0.74, 0.18), light: (0.84, 0.48, 0.02))    // Amber
    static let hot = adaptive(dark: (0.96, 0.38, 0.40), light: (0.84, 0.15, 0.18))     // Red
    /// High-contrast secondary text (>= 4.5:1 WCAG AA on translucent popover surfaces).
    static let secondaryText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.78)
            : NSColor(white: 0.0, alpha: 0.68)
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

extension NSImageView {
    func setTint(_ color: NSColor) {
        if contentTintColor !== color { contentTintColor = color }
    }
}

extension NSView {
    func setToolTipText(_ text: String?) {
        if toolTip != text { toolTip = text }
    }
}

// MARK: - SF Symbol helpers

enum Symbol {
    /// First name that resolves on this macOS version. Symbols introduced
    /// after the deployment target (e.g. thermometer.medium, SF Symbols 4 /
    /// macOS 13) resolve to nil on older systems, so callers pass the
    /// pre-rename name as a fallback instead of showing an empty icon.
    static func image(names: [String], size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        for name in names {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
                continue
            }
            let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            return image.withSymbolConfiguration(configuration)
        }
        return nil
    }

    static func image(name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage? {
        image(names: [name], size: size, weight: weight)
    }

    static func iconView(names: [String], color: NSColor, size: CGFloat) -> NSImageView {
        let imageView = NSImageView()
        imageView.image = image(names: names, size: size, weight: .medium)
        imageView.contentTintColor = color
        imageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: size + 4),
            imageView.heightAnchor.constraint(equalToConstant: size + 4),
        ])
        return imageView
    }

    static func iconView(name: String, color: NSColor, size: CGFloat) -> NSImageView {
        iconView(names: [name], color: color, size: size)
    }
}

// MARK: - Small view builders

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
