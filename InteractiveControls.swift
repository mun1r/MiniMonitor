import AppKit

// MARK: - Interactive controls

/// Shared input-modality state for focus-visible rings in the popover.
enum KeyboardFocusVisibility {
    static var isKeyboard = false
}

/// Shared activation behavior for the custom overview rows. Mouse click,
/// VoiceOver press, and Full Keyboard Access (Tab focus + Space/Return)
/// all funnel through `activate()` exactly once per activation. The row
/// is one accessibility button; its visual children are not separate
/// VoiceOver stops because the label/value summarize the row.
class PressableView: NSView {
    var onPress: (() -> Void)?
    var hoverCornerRadius: CGFloat = Theme.pillCornerRadius
    var hoverAlpha: CGFloat = Theme.pillRestingAlpha
    var showsRestingBackground = false {
        didSet { updateHoverBackground() }
    }
    /// Resting background alpha when `showsRestingBackground` is on.
    var restingAlpha: CGFloat = 0.035 {
        didSet { updateHoverBackground() }
    }
    /// Overview rows clear hover on activation because the page
    /// changes under the cursor.
    var clearsHoverOnActivate = true
    var showsHoverBackground = true {
        didSet { updateHoverBackground() }
    }
    var usesPointingHandCursor = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    /// Disabled pressables are plain static text: not focusable, no
    /// pointing-hand cursor, no hover/resting background, no
    /// activation.
    var isPressEnabled = true {
        didSet {
            guard isPressEnabled != oldValue else { return }
            if !isPressEnabled {
                isHovering = false
                isPressed = false
            }
            setAccessibilityRole(isPressEnabled ? .button : .staticText)
            updateHoverBackground()
            refreshFocusRing()
            window?.invalidateCursorRects(for: self)
        }
    }

    private var hoverArea: NSTrackingArea?
    private var isHovering = false
    private var isPressed = false
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Manual ring in draw(_:), gated by keyboard modality. AppKit's
        // exterior ring would also appear for the popover's initial
        // first responder and after mouse clicks.
        focusRingType = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityChildren([])
        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        addGestureRecognizer(click)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool {
        isPressEnabled && !isHiddenOrHasHiddenAncestor
    }

    @discardableResult
    func activate() -> Bool {
        guard isPressEnabled, !isHiddenOrHasHiddenAncestor, let onPress else { return false }
        if clearsHoverOnActivate, isHovering {
            isHovering = false
            updateHoverBackground()
        }
        onPress()
        return true
    }

    @objc private func handleClick() {
        KeyboardFocusVisibility.isKeyboard = false
        refreshFocusRing()
        _ = activate()
    }

    override func mouseDown(with event: NSEvent) {
        KeyboardFocusVisibility.isKeyboard = false
        refreshFocusRing()
        if isPressEnabled {
            isPressed = true
            updateHoverBackground()
        }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if isPressed {
            isPressed = false
            updateHoverBackground()
        }
        super.mouseUp(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        KeyboardFocusVisibility.isKeyboard = false
        refreshFocusRing()
        return activate()
    }

    override func keyDown(with event: NSEvent) {
        KeyboardFocusVisibility.isKeyboard = true
        refreshFocusRing()
        // Return (36), keypad Enter (76), Space (49). Ignore key repeat
        // so holding Space cannot activate repeatedly.
        switch event.keyCode {
        case 36, 49, 76:
            if !event.isARepeat {
                _ = activate()
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        // Tab/Shift-Tab traversal reaches here during the key-down event;
        // programmatic transfer after keyboard activation arrives with
        // modality already set. Initial/mouse focus stays ring-free.
        if NSApp.currentEvent?.type == .keyDown {
            KeyboardFocusVisibility.isKeyboard = true
        }
        let accepted = super.becomeFirstResponder()
        if accepted { refreshFocusRing() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { refreshFocusRing() }
        return resigned
    }

    func refreshFocusRing() {
        needsDisplay = true
    }

    func refreshAccessibilityDisplay() {
        updateHoverBackground()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isPressEnabled, KeyboardFocusVisibility.isKeyboard,
              window?.firstResponder === self else { return }
        let ring = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5),
            xRadius: hoverCornerRadius,
            yRadius: hoverCornerRadius)
        ring.lineWidth = 3
        NSColor.keyboardFocusIndicatorColor.setStroke()
        ring.stroke()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
            self.hoverArea = nil
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isCursorInside() { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        if isPressEnabled, usesPointingHandCursor {
            addCursorRect(visibleRect, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isPressEnabled else { return }
        isHovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        isPressed = false
        updateHoverBackground()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            DispatchQueue.main.async { [weak self] in self?.syncHoverWithCursor() }
        } else if isHovering {
            isHovering = false
            isPressed = false
            updateHoverBackground()
        }
    }

    private func isCursorInside() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point)
    }

    private func syncHoverWithCursor() {
        let hovering = isPressEnabled && isCursorInside()
        if hovering != isHovering {
            isHovering = hovering
            updateHoverBackground()
        }
        if hovering {
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Resting backgrounds snapshot a cgColor, so repaint on
        // appearance change even when not hovering.
        updateHoverBackground()
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = hoverCornerRadius
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard isPressEnabled, showsHoverBackground else {
                layer?.backgroundColor = NSColor.clear.cgColor
                return
            }
            let hover = Theme.increaseContrast
                ? min(hoverAlpha * 2.2, 0.22) : hoverAlpha
            let pressed = min(hover * 1.7, 0.28)
            let resting = Theme.contrastAlpha(
                normal: restingAlpha,
                increased: max(restingAlpha * 2, 0.09))
            layer?.backgroundColor = isPressed
                ? NSColor.labelColor.withAlphaComponent(pressed).cgColor
                : isHovering
                    ? NSColor.labelColor.withAlphaComponent(hover).cgColor
                    : showsRestingBackground
                        ? NSColor.labelColor.withAlphaComponent(resting).cgColor
                        : NSColor.clear.cgColor
        }
    }
}

/// Clickable wrapper for summary rows: subtle hover highlight and
/// pointing-hand cursor so each row reads as navigable to its detail page.
final class ClickableSectionView: PressableView {
    init(content: NSView, onClick: @escaping () -> Void) {
        super.init(frame: .zero)
        onPress = onClick
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        // Reassert after adding visual children: the row is one button.
        setAccessibilityChildren([])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Borderless button with a subtle resting pill, hover highlight, and
/// pointing-hand cursor so header/footer actions read as clickable on first open.
///
/// Deliberately NO tooltip on these buttons: hovering Back /
/// Activity Monitor / Quit / Speed test shifted the focus window
/// on Khan's Mac, while overview rows with the same tracking area,
/// hover highlight, and pointing-hand cursor but no tooltip did
/// not, and removing the tooltip (with the whole hover path, in an
/// intermediate build) stopped the shift. The tooltip, or its
/// combination with NSButton, is the suspected trigger; the exact
/// AppKit pathway is unproven. Context lives in accessibility
/// help instead. The rule is popover-wide: no element inside
/// the popover carries a tooltip (the menu-bar status item
/// tooltip is excepted, per Khan's observation). Do not re-add
/// a popover tooltip without re-testing hover focus on Khan's
/// Mac.
final class HoverButton: NSButton {
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 4
    var isActive = false {
        didSet { if isActive != oldValue { updateHoverBackground() } }
    }

    private var hoverArea: NSTrackingArea?
    private var isHovering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Manual keyboard-only ring; see PressableView.
        focusRingType = .none
        imageHugsTitle = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        focusRingType = .none
        imageHugsTitle = true
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + horizontalPadding * 2,
                      height: base.height + verticalPadding * 2)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if isCursorInside() { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        KeyboardFocusVisibility.isKeyboard = false
        refreshFocusRing()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        KeyboardFocusVisibility.isKeyboard = true
        refreshFocusRing()
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        if NSApp.currentEvent?.type == .keyDown {
            KeyboardFocusVisibility.isKeyboard = true
        }
        let accepted = super.becomeFirstResponder()
        if accepted { refreshFocusRing() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { refreshFocusRing() }
        return resigned
    }

    func refreshAccessibilityDisplay() {
        updateHoverBackground()
        refreshFocusRing()
    }

    func refreshFocusRing() {
        wantsLayer = true
        layer?.cornerRadius = Theme.pillCornerRadius
        let showsRing = KeyboardFocusVisibility.isKeyboard
            && window?.firstResponder === self
        layer?.borderWidth = showsRing ? 3 : 0
        layer?.borderColor = showsRing
            ? NSColor.keyboardFocusIndicatorColor.cgColor
            : NSColor.clear.cgColor
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverBackground()
    }

    // Reconcile hover state once onscreen and paint the resting pill immediately.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            // Convenience initializers may not funnel through init(frame:).
            focusRingType = .none
            imageHugsTitle = true
            updateHoverBackground()
            refreshFocusRing()
            DispatchQueue.main.async { [weak self] in self?.syncHoverWithCursor() }
        } else if isHovering {
            isHovering = false
            updateHoverBackground()
        }
    }

    private func isCursorInside() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point)
    }

    private func syncHoverWithCursor() {
        let hovering = isCursorInside()
        if hovering != isHovering {
            isHovering = hovering
            updateHoverBackground()
        }
        if hovering {
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverBackground()
        refreshFocusRing()
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = Theme.pillCornerRadius
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if isActive {
                color = Theme.cpu.withAlphaComponent(
                    isHovering
                        ? Theme.contrastAlpha(normal: 0.24, increased: 0.38)
                        : Theme.contrastAlpha(normal: 0.16, increased: 0.28))
            } else {
                color = NSColor.labelColor.withAlphaComponent(
                    isHovering
                        ? Theme.contrastAlpha(normal: Theme.pillHoverAlpha,
                                              increased: 0.24)
                        : Theme.contrastAlpha(normal: Theme.pillRestingAlpha,
                                              increased: 0.13))
            }
            layer?.backgroundColor = color.cgColor
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
