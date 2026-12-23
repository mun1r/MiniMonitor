import AppKit

// MARK: - 2. Network detail view (Dual ↓/↑ chart, session totals, IPs, Speed test)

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

final class NetworkDetailView: NSView {
    /// Fired when the speed-test row's height may have changed (the
    /// result label grows to two lines) so the popover can refit.
    var onLayoutChanged: (() -> Void)?

    private let downValueLabel: NSTextField
    private let upValueLabel: NSTextField
    private let dualChart: DualSparklineView
    private let sessionLabel: NSTextField
    private let ipEthControl: CopyIPControl
    private let ipWifiControl: CopyIPControl
    private let speedButton: HoverButton
    private let speedResultLabel: NSTextField

    private enum SpeedPhase {
        case idle
        case running
        case cancelling
    }

    // External timeout for the whole child (config fetch included). A
    // default parallel networkQuality run normally takes roughly
    // 15-20 s; 120 s leaves generous room for slow links and config
    // delays while still bounding a hung process, and Cancel is
    // available throughout. The tool's own -M cap is deliberately not
    // used: it would change the test's duration semantics.
    private static let speedTimeoutSeconds: TimeInterval = 120

    // The single in-flight run, shared across popover sessions: closing
    // the popover cancels the test, and reopening before the child has
    // exited adopts the cancelling run instead of starting a second
    // concurrent test.
    private static let activeRunLock = NSLock()
    private static var storedActiveRun: NetworkQualityRun?
    private static var activeRun: NetworkQualityRun? {
        get {
            activeRunLock.lock()
            defer { activeRunLock.unlock() }
            return storedActiveRun
        }
        set {
            activeRunLock.lock()
            storedActiveRun = newValue
            activeRunLock.unlock()
        }
    }

    /// Cancel any in-flight test (popover close, sleep). The child is
    /// terminated and reaped by the run's own lifecycle; a reopened
    /// popover adopts it in the cancelling state until it exits.
    static func cancelActiveSpeedTest() {
        activeRun?.requestStop(.closed)
    }

    /// App termination cannot wait for the kill-escalation timer, so
    /// stop the child and force-kill it if it is still running rather
    /// than leaving an orphan saturating the link.
    static func terminateActiveSpeedTestForQuit() {
        guard let run = activeRun else { return }
        run.requestStop(.closed)
        run.forceKill()
    }

    /// Last successful result, retained in memory across popover
    /// sessions (never UserDefaults) so reopening Network still shows
    /// it, labeled with its age. Expires after one hour; a later
    /// cancelled/failed run never replaces it.
    private struct RetainedSpeedResult {
        let summary: String
        let interfaceLabel: String
        let latencyCompact: String?
        let latencyDetail: String?
        let completedAt: Date
    }
    private static let retainedSpeedResultMaxAge: TimeInterval = 3600
    private static let retainedSpeedResultLock = NSLock()
    private static var storedRetainedSpeedResult: RetainedSpeedResult?
    private static var retainedSpeedResult: RetainedSpeedResult? {
        get {
            retainedSpeedResultLock.lock()
            defer { retainedSpeedResultLock.unlock() }
            guard let result = storedRetainedSpeedResult else { return nil }
            if !mm_elapsed_within_window(
                result.completedAt.timeIntervalSince1970,
                Date().timeIntervalSince1970,
                retainedSpeedResultMaxAge) {
                storedRetainedSpeedResult = nil
                return nil
            }
            return result
        }
        set {
            retainedSpeedResultLock.lock()
            storedRetainedSpeedResult = newValue
            retainedSpeedResultLock.unlock()
        }
    }

    private var speedPhase: SpeedPhase = .idle
    private var speedRun: NetworkQualityRun?
    private var speedGeneration = 0
    private var speedTimeoutWorkItem: DispatchWorkItem?
    /// True while the idle label is showing the retained result (with
    /// age), as opposed to a just-finished result in this session.
    /// `speedIdlePrefix` preserves a cancelled/failed state line above
    /// the retained result while its age label refreshes.
    private var showingRetainedSpeedResult = false
    private var speedIdlePrefix: String?
    private var speedIdleDetail: String?
    private var lastEthInterface = ""
    private var lastWifiInterface = ""
    private var lastEthIP = ""
    private var lastWifiIP = ""
    private var lastEthDisplayText = "-"
    private var lastWifiDisplayText = "-"
    private var lastEthUnavailableLabel = "Ethernet IPv4 unavailable"
    private var lastWifiUnavailableLabel = "Wi-Fi IPv4 unavailable"
    private var showingCopyFeedbackEth = false
    private var showingCopyFeedbackWifi = false
    private var copyFeedbackEthWorkItem: DispatchWorkItem?
    private var copyFeedbackWifiWorkItem: DispatchWorkItem?

    init(width: CGFloat) {
        downValueLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 14.5, weight: .bold))
        upValueLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 14.5, weight: .bold))

        dualChart = DualSparklineView()
        dualChart.primaryColor = Theme.cpu
        dualChart.secondaryColor = Theme.good
        dualChart.autoScaleFloor = 20_480.0
        dualChart.accessibilityBaseLabel = "Network throughput history"

        let (sessionRow, sessLbl) = makeKeyValueRow(key: "This session", value: "N/A", width: width)
        sessionLabel = sessLbl

        ipEthControl = CopyIPControl()
        ipWifiControl = CopyIPControl()

        speedButton = HoverButton(
            title: "Speed test",
            image: Symbol.image(name: "gauge.with.dots.needle.67percent", size: 12, weight: .medium) ?? NSImage(),
            target: nil,
            action: nil)
        speedButton.isBordered = false
        speedButton.imagePosition = .imageLeading
        speedButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        // Same neutral chrome as Back/footer; the gauge glyph and
        // pill carry the affordance, not a lone colored label.
        // The active (running) state keeps its tinted background.
        speedButton.contentTintColor = .labelColor
        speedButton.horizontalPadding = 8
        speedButton.verticalPadding = 4
        speedButton.setAccessibilityHelp("Run macOS built-in networkQuality speed test")

        speedResultLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                                     color: Theme.secondaryText)
        speedResultLabel.alignment = .right
        // Two lines: throughput, then the tested interface (or the
        // previous result after a cancelled/failed run).
        speedResultLabel.maximumNumberOfLines = 2
        speedResultLabel.lineBreakMode = .byTruncatingTail
        speedResultLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        speedButton.target = self
        speedButton.action = #selector(toggleSpeedTest)
        ipEthControl.onPress = { [weak self] in self?.copyEthIP() }
        ipWifiControl.onPress = { [weak self] in self?.copyWifiIP() }

        let downCol = makeStack(
            [Symbol.iconView(name: "arrow.down", color: Theme.cpu, size: 12),
             makeStack([downValueLabel,
                        makeLabel("Download", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let upCol = makeStack(
            [Symbol.iconView(name: "arrow.up", color: Theme.good, size: 12),
             makeStack([upValueLabel,
                        makeLabel("Upload", font: .systemFont(ofSize: 10.5), color: Theme.secondaryText)],
                       orientation: .vertical, alignment: .leading, spacing: 1)],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let ratesRow = makeStack([downCol, upCol], orientation: .horizontal, alignment: .centerY, spacing: 12)
        ratesRow.distribution = .fillEqually
        ratesRow.constrain(width: width)

        dualChart.constrain(width: width, height: 72)

        // "Local IPv4" title above full-width address rows with trailing
        // copy icons so both rows align vertically and never compress.
        let ipTitle = makeSectionTitle("Local IPv4")
        ipEthControl.constrain(width: width)
        ipWifiControl.constrain(width: width)
        let ipRow = makeStack([ipTitle, ipEthControl, ipWifiControl],
                              orientation: .vertical, alignment: .leading, spacing: 4)

        let speedRow = makeRow([speedButton, NSView(), speedResultLabel], width: width)

        let stack = makeStack(
            [ratesRow, dualChart, makeDetailDivider(width: width),
             sessionRow, makeDetailDivider(width: width),
             ipRow, makeDetailDivider(width: width),
             speedRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        addSubview(stack)
        stack.pinToEdges(of: self)

        // Reopening Network adopts a still-exiting run immediately
        // (closing the popover cancelled it) instead of showing an
        // idle Speed test button that would only adopt on click.
        // Otherwise a retained result is shown with its age.
        if let active = Self.activeRun {
            adoptSpeedTest(active)
        } else if Self.retainedSpeedResult != nil {
            showingRetainedSpeedResult = true
            renderRetainedSpeedResult()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        copyFeedbackEthWorkItem?.cancel()
        copyFeedbackWifiWorkItem?.cancel()
        speedTimeoutWorkItem?.cancel()
        speedRun?.requestStop(.closed)
    }

    func update(with m: MMMonitorSnapshot) {
        lastEthInterface = m.ethInterfaceText
        lastWifiInterface = m.wifiInterfaceText
        let rateOK = m.networkAvailable && m.networkRateAvailable
        downValueLabel.setText(rateOK ? formatRate(m.netInBps) : "N/A")
        upValueLabel.setText(rateOK ? formatRate(m.netOutBps) : "N/A")
        let rateHelp: String? = !m.networkAvailable
            ? "Network counters unavailable"
            : m.networkRateAvailable ? nil
            : "Rate unavailable: \(networkUnavailableLabel(m.networkUnavailableReason))"
        downValueLabel.setAccessibilityHelpIfChanged(rateHelp)
        upValueLabel.setAccessibilityHelpIfChanged(rateHelp)
        dualChart.update(primary: m.netInPoints, secondary: m.netOutPoints)
        sessionLabel.setText(m.networkAvailable
            ? "↓ \(formatBytes(m.netSessionInBytes))   ↑ \(formatBytes(m.netSessionOutBytes))"
            : "Counters unavailable")
        // Keep the retained result's age honest while the page is open;
        // expiry clears it instead of leaving an ancient "last" behind.
        if speedPhase == .idle, showingRetainedSpeedResult {
            renderRetainedSpeedResult()
        }

        if !m.networkIPLookupAvailable {
            // getifaddrs failed: one proven reason, not two duplicate
            // "IP unavailable" rows. Ethernet/Wi-Fi rows return when
            // the lookup succeeds again.
            lastEthIP = ""
            lastWifiIP = ""
            lastEthDisplayText = "Address lookup failed"
            lastEthUnavailableLabel = "Local IPv4 address lookup failed"
            configureIPControl(ipEthControl, interfaceName: "Ethernet",
                               ip: "", displayText: lastEthDisplayText,
                               unavailableLabel: lastEthUnavailableLabel,
                               showingFeedback: showingCopyFeedbackEth)
            if ipEthControl.isHidden != false { ipEthControl.isHidden = false }
            if ipWifiControl.isHidden != true { ipWifiControl.isHidden = true }
        } else {
            if m.ethConnected {
                let speed = m.ethLinkSpeedBps > 0 ? " · \(formatLinkSpeed(m.ethLinkSpeedBps))" : ""
                let ip = m.ethIPAddressText
                let hasIP = ip != "-" && !ip.isEmpty
                lastEthIP = hasIP ? ip : ""
                lastEthDisplayText = hasIP
                    ? "\(ip) (Ethernet\(speed))"
                    : "Ethernet · IPv4 unavailable"
                lastEthUnavailableLabel = "Ethernet IPv4 unavailable"
                configureIPControl(ipEthControl, interfaceName: "Ethernet",
                                   ip: lastEthIP,
                                   displayText: lastEthDisplayText,
                                   unavailableLabel: lastEthUnavailableLabel,
                                   showingFeedback: showingCopyFeedbackEth)
                if ipEthControl.isHidden != false { ipEthControl.isHidden = false }
            } else {
                lastEthIP = ""
                if ipEthControl.isHidden != true { ipEthControl.isHidden = true }
            }

            if m.wifiConnected {
                let ip = m.wifiIPAddressText
                let hasIP = ip != "-" && !ip.isEmpty
                lastWifiIP = hasIP ? ip : ""
                lastWifiDisplayText = hasIP
                    ? "\(ip) (Wi-Fi · \(m.wifiRSSI) dBm)"
                    : "Wi-Fi · IPv4 unavailable"
                lastWifiUnavailableLabel = "Wi-Fi IPv4 unavailable"
                configureIPControl(ipWifiControl, interfaceName: "Wi-Fi",
                                   ip: lastWifiIP,
                                   displayText: lastWifiDisplayText,
                                   unavailableLabel: lastWifiUnavailableLabel,
                                   showingFeedback: showingCopyFeedbackWifi)
                if ipWifiControl.isHidden != false { ipWifiControl.isHidden = false }
            } else if !m.ethConnected {
                lastWifiIP = ""
                lastWifiDisplayText = !m.networkHasIPv4 && m.wifiPowerOn
                    ? "No IPv4 address"
                    : m.wifiPowerOn
                        ? "No Ethernet or Wi-Fi" : "Wi-Fi off · no Ethernet"
                lastWifiUnavailableLabel = lastWifiDisplayText
                configureIPControl(ipWifiControl, interfaceName: "Wi-Fi",
                                   ip: "",
                                   displayText: lastWifiDisplayText,
                                   unavailableLabel: lastWifiUnavailableLabel,
                                   showingFeedback: showingCopyFeedbackWifi)
                if ipWifiControl.isHidden != false { ipWifiControl.isHidden = false }
            } else {
                lastWifiIP = ""
                if ipWifiControl.isHidden != true { ipWifiControl.isHidden = true }
            }
        }
    }

    /// One non-focusable copy control per interface. With an
    /// address it shows the static copy glyph/background and is
    /// an accessibility button ("Copy Ethernet IPv4 address",
    /// value the address) for VoiceOver press; without one it is
    /// plain static text naming the unavailable state, never a
    /// copyable placeholder. No tooltip: the visible glyph is
    /// the affordance, and a tooltip window is one more hover
    /// surface this control deliberately does not have.
    /// While copy feedback is showing, the visible text and
    /// accessibility value stay on the feedback; the label still
    /// tracks the current address if it changes underneath.
    private func configureIPControl(_ control: CopyIPControl,
                                    interfaceName: String,
                                    ip: String,
                                    displayText: String,
                                    unavailableLabel: String,
                                    showingFeedback: Bool) {
        let hasIP = !ip.isEmpty
        control.setCopyEnabled(hasIP)
        if !showingFeedback {
            control.label.setText(displayText)
            control.label.setColor(hasIP ? .labelColor
                                         : Theme.secondaryText)
        }
        // Accessibility strings are written only on change, so a
        // refresh tick under a hovering cursor touches nothing.
        if hasIP {
            control.setAccessibilityLabelIfChanged(
                "Copy \(interfaceName) IPv4 address")
            control.setAccessibilityHelpIfChanged(
                "Copies \(ip) to the clipboard")
            if !showingFeedback {
                control.setAccessibilityValueIfChanged(ip)
            }
        } else {
            control.setAccessibilityLabelIfChanged(unavailableLabel)
            control.setAccessibilityHelpIfChanged(nil)
            if !showingFeedback {
                control.setAccessibilityValueIfChanged(unavailableLabel)
            }
        }
    }

    private func copyEthIP() {
        copyIP(lastEthIP, control: ipEthControl, isEth: true)
    }

    private func copyWifiIP() {
        copyIP(lastWifiIP, control: ipWifiControl, isEth: false)
    }

    private func copyIP(_ ip: String, control: CopyIPControl, isEth: Bool) {
        guard !ip.isEmpty, control.isCopyEnabled else { return }
        // "Copied" only when the write provably landed: clearing
        // took pasteboard ownership (change count moved) and the
        // string write reported success without another owner
        // racing in between. Anything else is honest failure
        // feedback, never a false Copied.
        let pasteboard = NSPasteboard.general
        let countBefore = pasteboard.changeCount
        let clearedCount = pasteboard.clearContents()
        let wrote = pasteboard.setString(ip, forType: .string)
        let copied = clearedCount != countBefore && wrote
            && pasteboard.changeCount == clearedCount

        if isEth {
            copyFeedbackEthWorkItem?.cancel()
            showingCopyFeedbackEth = true
        } else {
            copyFeedbackWifiWorkItem?.cancel()
            showingCopyFeedbackWifi = true
        }
        if copied {
            control.showFeedback(text: "Copied \(ip)", color: Theme.good,
                                 iconName: "checkmark")
            control.setAccessibilityValueIfChanged("Copied \(ip)")
        } else {
            control.showFeedback(text: "Copy failed", color: Theme.hot,
                                 iconName: "exclamationmark.triangle")
            control.setAccessibilityValueIfChanged("Copy failed for \(ip)")
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if isEth {
                self.showingCopyFeedbackEth = false
                self.copyFeedbackEthWorkItem = nil
                self.ipEthControl.clearFeedback(
                    displayText: self.lastEthDisplayText)
                self.ipEthControl.setAccessibilityValueIfChanged(
                    self.lastEthIP.isEmpty
                        ? self.lastEthUnavailableLabel : self.lastEthIP)
            } else {
                self.showingCopyFeedbackWifi = false
                self.copyFeedbackWifiWorkItem = nil
                self.ipWifiControl.clearFeedback(
                    displayText: self.lastWifiDisplayText)
                self.ipWifiControl.setAccessibilityValueIfChanged(
                    self.lastWifiIP.isEmpty
                        ? self.lastWifiUnavailableLabel : self.lastWifiIP)
            }
        }
        if isEth {
            copyFeedbackEthWorkItem = work
        } else {
            copyFeedbackWifiWorkItem = work
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    @objc private func toggleSpeedTest() {
        switch speedPhase {
        case .running:
            cancelSpeedTest(reason: .user)
        case .cancelling:
            // The child has not exited yet; starting another test now
            // would run two tests concurrently.
            return
        case .idle:
            startOrAdoptSpeedTest()
        }
    }

    private func startOrAdoptSpeedTest() {
        if let active = Self.activeRun {
            adoptSpeedTest(active)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
        proc.arguments = ["-c"]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        let run = NetworkQualityRun(process: proc,
                                    stdoutPipe: stdoutPipe,
                                    stderrPipe: stderrPipe)
        speedGeneration += 1
        let generation = speedGeneration
        speedRun = run
        speedPhase = .running
        showingRetainedSpeedResult = false
        speedIdlePrefix = nil
        speedIdleDetail = nil
        registerSpeedHandlers(run: run, generation: generation)
        Self.activeRun = run
        renderSpeedButton()
        setSpeedMessage(messageWithLast("Testing…"))

        do {
            try run.launch()
        } catch {
            if Self.activeRun === run { Self.activeRun = nil }
            speedRun = nil
            speedPhase = .idle
            renderSpeedButton()
            showIdleSpeedState("Launch failed",
                               detail: boundedDetail(error.localizedDescription))
            return
        }
        scheduleSpeedTimeout(run: run, generation: generation)
    }

    /// A previous popover session's run is still exiting (or, if it was
    /// never stopped, still running): adopt it instead of overlapping.
    private func adoptSpeedTest(_ run: NetworkQualityRun) {
        speedGeneration += 1
        let generation = speedGeneration
        speedRun = run
        speedPhase = run.currentStopReason == nil ? .running : .cancelling
        showingRetainedSpeedResult = false
        speedIdlePrefix = nil
        speedIdleDetail = nil
        registerSpeedHandlers(run: run, generation: generation)
        renderSpeedButton()
        setSpeedMessage(messageWithLast(speedPhase == .running
                                        ? "Testing…" : "Cancelling…"))
        if speedPhase == .running {
            scheduleSpeedTimeout(run: run, generation: generation)
        }
    }

    private func registerSpeedHandlers(run: NetworkQualityRun, generation: Int) {
        run.addFinishHandler { [weak run] _ in
            guard let run, Self.activeRun === run else { return }
            Self.activeRun = nil
        }
        run.addStopHandler { [weak self, weak run] reason in
            guard let self, let run else { return }
            self.speedTestStopRequested(run: run, generation: generation,
                                        reason: reason)
        }
        run.addFinishHandler { [weak self, weak run] outcome in
            guard let self, let run else { return }
            self.speedTestDidFinish(run: run, generation: generation,
                                    outcome: outcome)
        }
    }

    private func scheduleSpeedTimeout(run: NetworkQualityRun, generation: Int) {
        speedTimeoutWorkItem?.cancel()
        // Adopted runs keep their original deadline: remaining time is
        // 120 s minus the run's age, never a fresh 120 s.
        let remaining = Self.speedTimeoutSeconds - run.ageSeconds
        if remaining <= 0 {
            cancelSpeedTest(reason: .timeout)
            return
        }
        let workItem = DispatchWorkItem { [weak self, weak run] in
            guard let self, let run, self.speedRun === run,
                  self.speedGeneration == generation,
                  self.speedPhase == .running else { return }
            self.cancelSpeedTest(reason: .timeout)
        }
        speedTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining,
                                      execute: workItem)
    }

    private func cancelSpeedTest(reason: NetworkQualityRun.StopReason) {
        guard speedPhase == .running, let run = speedRun else { return }
        speedPhase = .cancelling
        speedTimeoutWorkItem?.cancel()
        speedTimeoutWorkItem = nil
        renderSpeedButton()
        setSpeedMessage(messageWithLast(reason == .timeout
                                        ? "Timed out · stopping…" : "Cancelling…"))
        run.requestStop(reason)
    }

    private func speedTestStopRequested(run: NetworkQualityRun, generation: Int,
                                        reason: NetworkQualityRun.StopReason) {
        guard speedRun === run, speedGeneration == generation,
              speedPhase != .idle else { return }
        speedPhase = .cancelling
        speedTimeoutWorkItem?.cancel()
        speedTimeoutWorkItem = nil
        renderSpeedButton()
        setSpeedMessage(messageWithLast(reason == .timeout
                                        ? "Timed out · stopping…" : "Cancelling…"))
    }

    private func speedTestDidFinish(run: NetworkQualityRun, generation: Int,
                                    outcome: NetworkQualityRun.Outcome) {
        guard speedRun === run, speedGeneration == generation else { return }
        speedTimeoutWorkItem?.cancel()
        speedTimeoutWorkItem = nil
        speedRun = nil
        speedPhase = .idle
        renderSpeedButton()

        let result = classifySpeedOutcome(outcome)
        if let summary = result.summary {
            Self.retainedSpeedResult = RetainedSpeedResult(
                summary: summary,
                interfaceLabel: result.interfaceLabel ?? "interface unknown",
                latencyCompact: result.latencyCompact,
                latencyDetail: result.latencyDetail,
                completedAt: Date())
            showingRetainedSpeedResult = false
            speedIdlePrefix = nil
            speedIdleDetail = nil
            setSpeedMessage(result.text, detail: result.detail)
        } else {
            // Cancelled/failed/timed-out runs never replace the last
            // result silently: it stays visible, labeled as previous
            // with its age.
            showIdleSpeedState(result.text, detail: result.detail)
        }
    }

    private func renderSpeedButton() {
        switch speedPhase {
        case .idle:
            speedButton.title = "Speed test"
            speedButton.isEnabled = true
            speedButton.isActive = false
            speedButton.setAccessibilityHelp("Run macOS built-in networkQuality speed test")
            speedButton.setAccessibilityLabel("Run speed test")
        case .running:
            speedButton.title = "Cancel"
            speedButton.isEnabled = true
            speedButton.isActive = true
            speedButton.setAccessibilityHelp("Cancel the running speed test")
            speedButton.setAccessibilityLabel("Cancel speed test")
        case .cancelling:
            speedButton.title = "Cancelling…"
            speedButton.isEnabled = false
            speedButton.isActive = true
            speedButton.setAccessibilityHelp("Waiting for networkQuality to exit")
            speedButton.setAccessibilityLabel("Cancelling speed test")
        }
    }

    private func setSpeedMessage(_ message: String, detail: String? = nil) {
        // The retained-result age re-renders every refresh; only a
        // real text change can change the row height, so only then
        // ask the popover to refit.
        let textChanged = speedResultLabel.stringValue != message
        speedResultLabel.setText(message)
        // Detail (error/latency/interface) lives in accessibility
        // help, never a tooltip: popover tooltips shift focus.
        speedResultLabel.setAccessibilityHelpIfChanged(detail)
        let spoken = message.replacingOccurrences(of: "\n", with: ", ")
        speedResultLabel.setAccessibilityLabelIfChanged(spoken)
        if textChanged { onLayoutChanged?() }
    }

    private func retainedAgeText(_ result: RetainedSpeedResult) -> String {
        formatAge(Date().timeIntervalSince(result.completedAt))
    }

    private func messageWithLast(_ state: String) -> String {
        guard let retained = Self.retainedSpeedResult else { return state }
        let latencySuffix = retained.latencyCompact.map { " · \($0)" } ?? ""
        return "\(state)\nlast \(retained.summary)\(latencySuffix) · \(retainedAgeText(retained)) · \(retained.interfaceLabel)"
    }

    /// Idle label after a cancelled/failed run, or on reopen: the
    /// retained result with age, under any state prefix.
    private func showIdleSpeedState(_ state: String, detail: String?) {
        speedIdlePrefix = state
        speedIdleDetail = detail
        showingRetainedSpeedResult = Self.retainedSpeedResult != nil
        if showingRetainedSpeedResult {
            renderRetainedSpeedResult()
        } else {
            setSpeedMessage(state, detail: detail)
        }
    }

    private func renderRetainedSpeedResult() {
        guard let retained = Self.retainedSpeedResult else {
            showingRetainedSpeedResult = false
            if let prefix = speedIdlePrefix {
                setSpeedMessage(prefix, detail: speedIdleDetail)
            } else {
                setSpeedMessage("")
            }
            return
        }
        let age = retainedAgeText(retained)
        let latencySuffix = retained.latencyCompact.map { " · \($0)" } ?? ""
        let detailSuffix = retained.latencyDetail.map { " · \($0)" } ?? ""
        let baseDetail = "Last successful speed test via \(retained.interfaceLabel), \(age)\(detailSuffix)"
        if let prefix = speedIdlePrefix {
            setSpeedMessage(
                "\(prefix)\nlast \(retained.summary)\(latencySuffix) · \(age) · \(retained.interfaceLabel)",
                detail: speedIdleDetail ?? baseDetail)
        } else {
            setSpeedMessage(
                "last \(retained.summary)\n\(age) · \(retained.interfaceLabel)\(latencySuffix)",
                detail: baseDetail)
        }
    }

    private struct SpeedClassification {
        let text: String
        let detail: String?
        /// Non-nil only for a successful measurement.
        let summary: String?
        var interfaceLabel: String? = nil
        var latencyCompact: String? = nil
        var latencyDetail: String? = nil
    }

    private func classifySpeedOutcome(
        _ outcome: NetworkQualityRun.Outcome) -> SpeedClassification {
        let stderrDetail = Self.stderrSnippet(outcome)
        switch outcome.stopReason {
        case .user, .closed:
            return SpeedClassification(text: "Cancelled",
                                       detail: stderrDetail, summary: nil)
        case .timeout:
            return SpeedClassification(
                text: "Timed out after \(Int(Self.speedTimeoutSeconds)) s",
                detail: stderrDetail, summary: nil)
        case nil:
            break
        }
        if outcome.terminatedBySignal {
            return SpeedClassification(
                text: "Failed (signal \(outcome.terminationStatus))",
                detail: stderrDetail, summary: nil)
        }
        if outcome.terminationStatus != 0 {
            return SpeedClassification(
                text: "Failed (exit \(outcome.terminationStatus))",
                detail: stderrDetail, summary: nil)
        }
        if outcome.stdoutTruncated {
            return SpeedClassification(text: "Invalid output (too large)",
                                       detail: stderrDetail, summary: nil)
        }
        guard let json = try? JSONSerialization.jsonObject(with: outcome.stdout)
                as? [String: Any] else {
            return SpeedClassification(text: "Invalid output",
                                       detail: stderrDetail, summary: nil)
        }
        // The man page documents error_code/error_domain for a test that
        // could not complete; such a run is a failure even when the
        // process exits 0, and any partial fields are not a result.
        if jsonErrorFieldsProveFailure(code: json["error_code"],
                                       domain: json["error_domain"]) {
            var text = "Failed"
            if let code = jsonNumber(json["error_code"]),
               code.isFinite, abs(code) <= 1_000_000 {
                text = "Failed (error \(Int(code)))"
            }
            let domain = (json["error_domain"] as? String)
                .flatMap(boundedDetail)
            return SpeedClassification(text: text,
                                       detail: domain ?? stderrDetail,
                                       summary: nil)
        }
        guard let dlBps = jsonNumber(json["dl_throughput"]),
              let ulBps = jsonNumber(json["ul_throughput"]),
              mm_speed_test_throughputs_valid(dlBps, ulBps) else {
            return SpeedClassification(text: "Invalid output",
                                       detail: stderrDetail, summary: nil)
        }
        let interface = sanitizedInterfaceName(json["interface_name"])
        let interfaceLabel = interface.map { friendlyInterfaceLabel($0) }
            ?? "interface unknown"
        let latency = speedLatencySummary(
            responsivenessRPM: jsonNumber(json["responsiveness"]),
            dlResponsivenessRPM: jsonNumber(json["dl_responsiveness"]),
            ulResponsivenessRPM: jsonNumber(json["ul_responsiveness"]),
            baseRttMs: jsonNumber(json["base_rtt"]))
        // Summary carries throughput only; interface and latency are
        // stored/rendered separately so retained text never duplicates them.
        let summary = "↓ \(formatMbpsValue(dlBps)) · ↑ \(formatMbpsValue(ulBps)) Mbps"
        let secondLine = latency.map { "\(interfaceLabel) · \($0.compact)" } ?? interfaceLabel
        let detail = latency.map { "networkQuality via \(interfaceLabel) · \($0.detail)" }
            ?? "networkQuality via \(interfaceLabel)"
        return SpeedClassification(
            text: "\(summary)\n\(secondLine)",
            detail: detail,
            summary: summary,
            interfaceLabel: interfaceLabel,
            latencyCompact: latency?.compact,
            latencyDetail: latency?.detail)
    }

    /// Friendly label only on an exact match with a currently connected
    /// Ethernet/Wi-Fi interface from the sampler; otherwise the raw
    /// name is shown without guessing what kind of interface it is.
    private func friendlyInterfaceLabel(_ name: String) -> String {
        if !lastEthInterface.isEmpty, name == lastEthInterface {
            return "Ethernet (\(name))"
        }
        if !lastWifiInterface.isEmpty, name == lastWifiInterface {
            return "Wi-Fi (\(name))"
        }
        return name
    }

    private static func stderrSnippet(
        _ outcome: NetworkQualityRun.Outcome) -> String? {
        let text = String(decoding: outcome.stderr, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                return boundedDetail(trimmed)
            }
        }
        return nil
    }


}
