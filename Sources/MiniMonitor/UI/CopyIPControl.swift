import AppKit

/// IPv4 address with a static copy affordance: a small
/// `doc.on.doc` glyph and a faint resting background, drawn once
/// and never changed by hover. Khan reported that hovering the
/// address switched window focus even after hover tracking was
/// removed from the previous focusable control, so this view is
/// deliberately NOT a `PressableView` and NOT focusable: it
/// refuses first responder, installs no tracking area or cursor
/// rect, handles no keys, and carries no tooltip. Interaction is
/// the original main-line basis — a click gesture on a
/// non-focusable view — plus one accessibility button with
/// VoiceOver press. The trade-off is Tab + Space/Return: a
/// keyboard-focusable address is exactly what had to go, so
/// keyboard-only copy is no longer offered; VoiceOver press
/// remains. With no address the glyph/background disappear and
/// the text is static, so a placeholder can never be copied.
final class CopyIPControl: NSView {
    let label: NSTextField
    var onPress: (() -> Void)?
    private(set) var isCopyEnabled = false

    private let iconView: NSImageView
    private var feedbackMinLabelWidth: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        label = makeLabel(
            "-",
            font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium))
        label.alignment = .left
        iconView = NSImageView()
        iconView.contentTintColor = Theme.secondaryText
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Theme.pillCornerRadius
        focusRingType = .none
        label.translatesAutoresizingMaskIntoConstraints = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = makeStack([label, spacer, iconView], orientation: .horizontal,
                              alignment: .centerY, spacing: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // Padding and the glyph's 12pt slot are constant whether
        // or not an address is available, so the row never shifts
        // or shrinks when an address appears or disappears; only
        // the glyph image and background come and go.
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor,
                                           constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor,
                                            constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor,
                                       constant: 4.5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor,
                                          constant: -4.5),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        addGestureRecognizer(
            NSClickGestureRecognizer(target: self, action: #selector(handleClick)))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        label.setAccessibilityElement(false)
        iconView.setAccessibilityElement(false)
        setAccessibilityChildren([])
        updateBackground()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Never in the key-view loop: hover or click must not move
    /// first responder, and Tab skips the address entirely.
    override var acceptsFirstResponder: Bool { false }

    /// The whole row is the click target; the label and glyph
    /// never take the hit themselves.
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func setCopyEnabled(_ enabled: Bool) {
        guard enabled != isCopyEnabled else { return }
        isCopyEnabled = enabled
        iconView.image = enabled
            ? Symbol.image(name: "doc.on.doc", size: 10, weight: .medium)
            : nil
        iconView.contentTintColor = Theme.secondaryText
        setAccessibilityRole(enabled ? .button : .staticText)
        updateBackground()
    }

    @objc private func handleClick() {
        guard isCopyEnabled, !isHiddenOrHasHiddenAncestor else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isCopyEnabled, !isHiddenOrHasHiddenAncestor, let onPress else {
            return false
        }
        onPress()
        return true
    }

    /// Feedback swaps the glyph (checkmark / warning triangle,
    /// tinted to match) and holds the label at least as wide as
    /// the address text it replaced, so the pill does not jump
    /// narrower for the feedback second. Still fully static:
    /// nothing here responds to mouse movement.
    func showFeedback(text: String, color: NSColor, iconName: String) {
        let heldWidth = max(label.bounds.width,
                            feedbackMinLabelWidth?.constant ?? 0)
        if heldWidth > 0 {
            if let feedbackMinLabelWidth {
                feedbackMinLabelWidth.constant = heldWidth
            } else {
                let constraint = label.widthAnchor.constraint(
                    greaterThanOrEqualToConstant: heldWidth)
                constraint.isActive = true
                feedbackMinLabelWidth = constraint
            }
        }
        iconView.image = Symbol.image(name: iconName, size: 10,
                                      weight: .medium)
        iconView.contentTintColor = color
        label.setText(text)
        label.setColor(color)
    }

    func clearFeedback(displayText: String) {
        feedbackMinLabelWidth?.isActive = false
        feedbackMinLabelWidth = nil
        iconView.image = isCopyEnabled
            ? Symbol.image(name: "doc.on.doc", size: 10, weight: .medium)
            : nil
        iconView.contentTintColor = Theme.secondaryText
        label.setText(displayText)
        label.setColor(isCopyEnabled ? .labelColor : Theme.secondaryText)
    }

    /// Increase Contrast toggled while Network is open: the
    /// background is a cgColor snapshot, so re-resolve it (and
    /// the glyph tint) like the other controls' refresh path.
    func refreshAccessibilityDisplay() {
        updateBackground()
        iconView.needsDisplay = true
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    /// Static resting background only — no hover or pressed
    /// state exists, so nothing here runs on mouse movement.
    private func updateBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let alpha = Theme.contrastAlpha(normal: Theme.pillRestingAlpha,
                                            increased: 0.13)
            layer?.backgroundColor = isCopyEnabled
                ? NSColor.labelColor.withAlphaComponent(alpha).cgColor
                : NSColor.clear.cgColor
        }
    }
}

