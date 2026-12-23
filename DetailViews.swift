import AppKit
import Darwin

// MARK: - Detail page navigation

enum DetailPage: Equatable {
    case overview
    case system
    case network
    case disk
    case power

    var title: String {
        switch self {
        case .overview: return "MiniMonitor"
        case .system:   return "System"
        case .network:  return "Network"
        case .disk:     return "Disk"
        case .power:    return "Power"
        }
    }
}

// MARK: - Shared detail card & key-value builders

private final class BadgePillView: NSView {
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

private func makeDetailDivider(width: CGFloat) -> HairlineView {
    let line = HairlineView()
    line.constrain(width: width, height: 1)
    return line
}

private func makeKeyValueRow(key: String, value: String, width: CGFloat)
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

// MARK: - 1. System detail view (charts, Memory breakdown, Uptime)

final class SystemDetailView: NSView {
    private let cpuBar: PillBarView
    private let cpuPctLabel: NSTextField
    private let cpuChart: SparklineView
    private let gpuBar: PillBarView
    private let gpuPctLabel: NSTextField
    private let gpuChart: SparklineView
    private let pressureBadge: BadgePillView
    private let memTotalLabel: NSTextField
    private let memAppLabel: NSTextField
    private let memWiredLabel: NSTextField
    private let memCompLabel: NSTextField
    private let memCacheLabel: NSTextField
    private let memSwapLabel: NSTextField
    private let memChart: SparklineView
    private let uptimeLabel: NSTextField

    init(width: CGFloat) {
        cpuBar = PillBarView()
        cpuBar.fillColor = Theme.cpu
        cpuBar.setAccessibilityLabel("CPU utilization")
        cpuBar.accessibilityValueSuffix = "%"
        cpuPctLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        cpuPctLabel.alignment = .right
        cpuChart = SparklineView()
        cpuChart.lineColor = Theme.cpu
        cpuChart.spanLabel = "2m"
        cpuChart.showScaleLabel = true
        cpuChart.setAccessibilityLabel("CPU history, scale 0 to 100 percent")

        gpuBar = PillBarView()
        gpuBar.fillColor = Theme.gpu
        gpuBar.setAccessibilityLabel("GPU utilization")
        gpuBar.accessibilityValueSuffix = "%"
        gpuPctLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold))
        gpuPctLabel.alignment = .right
        gpuChart = SparklineView()
        gpuChart.lineColor = Theme.gpu
        gpuChart.spanLabel = "2m"
        gpuChart.showScaleLabel = true
        gpuChart.setAccessibilityLabel("GPU history, scale 0 to 100 percent")

        pressureBadge = BadgePillView(text: "● Unknown", textColor: Theme.secondaryText)
        memTotalLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        memTotalLabel.alignment = .right

        let (appRow, appLbl) = makeKeyValueRow(key: "App", value: "N/A", width: width)
        let (wiredRow, wiredLbl) = makeKeyValueRow(key: "Wired", value: "N/A", width: width)
        let (compRow, compLbl) = makeKeyValueRow(key: "Compressed", value: "N/A", width: width)
        let (cacheRow, cacheLbl) = makeKeyValueRow(key: "Cached files", value: "N/A", width: width)
        let (swapRow, swapLbl) = makeKeyValueRow(key: "Swap used", value: "N/A", width: width)
        memAppLabel = appLbl
        memWiredLabel = wiredLbl
        memCompLabel = compLbl
        memCacheLabel = cacheLbl
        memSwapLabel = swapLbl

        memChart = SparklineView()
        memChart.lineColor = Theme.memory
        memChart.spanLabel = "2m"
        memChart.showScaleLabel = true
        memChart.setAccessibilityLabel("Memory history, scale 0 to 100 percent")

        uptimeLabel = makeLabel("Up for --", font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                                color: Theme.secondaryText)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let cpuLabel = makeLabel("CPU", font: .systemFont(ofSize: 12.5, weight: .medium))
        cpuLabel.constrain(width: 36)
        cpuBar.constrain(width: width - 102, height: 6)
        let cpuBarRow = makeRow([cpuLabel, cpuBar, NSView(), cpuPctLabel], width: width, spacing: 6)

        cpuChart.constrain(width: width, height: 44)

        let gpuLabel = makeLabel("GPU", font: .systemFont(ofSize: 12.5, weight: .medium))
        gpuLabel.constrain(width: 36)
        gpuBar.constrain(width: width - 102, height: 6)
        let gpuBarRow = makeRow([gpuLabel, gpuBar, NSView(), gpuPctLabel], width: width, spacing: 6)

        gpuChart.constrain(width: width, height: 44)

        let memTitle = makeSectionTitle("Memory")
        let memPressureLeft = makeStack(
            [makeLabel("Pressure", font: .systemFont(ofSize: 11.5), color: Theme.secondaryText),
             pressureBadge],
            orientation: .horizontal, alignment: .centerY, spacing: 6)
        let memTopRow = makeRow([memPressureLeft, NSView(), memTotalLabel], width: width)

        memChart.constrain(width: width, height: 42)

        let uptimeRow = makeStack(
            [Symbol.iconView(name: "clock", color: Theme.secondaryText, size: 12), uptimeLabel],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        let stack = makeStack(
            [cpuBarRow, cpuChart, gpuBarRow, gpuChart, makeDetailDivider(width: width),
             memTitle, memTopRow, appRow, wiredRow, compRow, cacheRow, swapRow, memChart,
             makeDetailDivider(width: width), uptimeRow],
            orientation: .vertical, alignment: .leading, spacing: 4.5)
        addSubview(stack)
        stack.pinToEdges(of: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(with m: MMMonitorSnapshot) {
        cpuBar.update(progress: m.cpuUsage / 100.0, available: m.cpuAvailable)
        cpuPctLabel.setText(m.cpuAvailable ? percentText(m.cpuUsage, detail: true) : "N/A")
        cpuPctLabel.setAccessibilityHelpIfChanged(m.cpuAvailable ? nil : "CPU counters unavailable")
        cpuChart.update(values: m.cpuPoints)

        gpuBar.update(progress: m.gpuUsage / 100.0, available: m.gpuAvailable)
        gpuPctLabel.setText(m.gpuAvailable ? percentText(m.gpuUsage, detail: true) : "N/A")
        gpuPctLabel.setAccessibilityHelpIfChanged(m.gpuAvailable ? nil : "GPU utilization unavailable")
        gpuChart.update(values: m.gpuPoints)

        let pressure = m.memoryAvailable ? m.memoryPressureText : "Unavailable"
        let pColor: NSColor = !m.memoryAvailable || pressure == "Unknown"
            ? Theme.secondaryText
            : pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : Theme.good
        pressureBadge.label.setText("● \(pressure)")
        pressureBadge.setAccessibilityHelpIfChanged(m.memoryAvailable
            ? nil : "Memory statistics unavailable")
        pressureBadge.label.setColor(pColor)
        pressureBadge.pillColor = pColor.withAlphaComponent(0.16)

        memTotalLabel.setText(m.memoryAvailable
            ? memoryText(usedGB: m.memoryUsedGB, totalGB: m.memoryTotalGB,
                         detail: true) : "N/A")
        memAppLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memAppGB) : "N/A")
        memWiredLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memWiredGB) : "N/A")
        memCompLabel.setText(m.memoryAvailable
            ? (m.memCompressedGB < 1.0
                ? format("%.0f MB", m.memCompressedGB * 1024.0)
                : format("%.2f GB", m.memCompressedGB)) : "N/A")
        memCacheLabel.setText(m.memoryAvailable ? format("%.2f GB", m.memCachedGB) : "N/A")
        memSwapLabel.setAccessibilityHelpIfChanged(!m.swapAvailable
            ? "Swap statistics unavailable"
            : m.swapUsedGB > 0.001
                ? "macOS may keep inactive pages in swap even while memory pressure is Normal"
                : nil)
        memSwapLabel.setText(!m.swapAvailable ? "N/A"
            : m.swapUsedGB > 0.001
                ? format("%.2f / %.1f GB", m.swapUsedGB, m.swapTotalGB)
                : "Zero KB")
        memChart.update(values: m.memPoints)
        uptimeLabel.setText("Up for \(formatUptime(ProcessInfo.processInfo.systemUptime))")
    }
}

// MARK: - 2. Network detail view (Dual ↓/↑ chart, session totals, IPs, Speed test)

/// One `networkQuality -c` child process and its pipe lifecycle.
///
/// Stdout and stderr are drained concurrently from launch (never after
/// waiting for exit), each retaining only a bounded prefix while excess
/// output is discarded, so a noisy child can neither deadlock on a full
/// pipe nor grow memory without bound. Completion is delivered once, on
/// the main queue, after the process has exited and both pipes reached
/// EOF (or a short post-exit drain deadline passes, in case a descendant
/// keeps a pipe open). Stop requests terminate the child and escalate to
/// SIGKILL after a grace period; the first stop reason wins.
private final class NetworkQualityRun {
    enum StopReason {
        case user
        case timeout
        case closed
    }

    struct Outcome {
        let stopReason: StopReason?
        let terminationStatus: Int32
        let terminatedBySignal: Bool
        let stdout: Data
        let stdoutTruncated: Bool
        let stderr: Data
        let stderrTruncated: Bool
    }

    private struct State {
        var stopReason: StopReason?
        var processExited = false
        var terminationStatus: Int32 = 0
        var terminatedBySignal = false
        var stdout = Data()
        var stdoutTruncated = false
        var stdoutEOF = false
        var stderr = Data()
        var stderrTruncated = false
        var stderrEOF = false
        var outcome: Outcome?
        var finishHandlers: [(Outcome) -> Void] = []
        var stopHandlers: [(StopReason) -> Void] = []
    }

    // The JSON summary is normally a few tens of KB (latency arrays
    // included); 1 MB is generous headroom, not an expected size.
    private static let stdoutCap = 1_048_576
    private static let stderrCap = 65_536
    private static let killGraceSeconds: TimeInterval = 5
    private static let drainDeadlineSeconds: TimeInterval = 2

    private let process: Process
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let startedAt = Date()
    // NSLock rather than OSAllocatedUnfairLock: the state holds handler
    // closures, which are not Sendable.
    private let stateLock = NSLock()
    private var state = State()

    private func withState<T>(_ body: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&state)
    }

    init(process: Process, stdoutPipe: Pipe, stderrPipe: Pipe) {
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
    }

    var currentStopReason: StopReason? {
        withState { $0.stopReason }
    }

    /// Age since creation, so an adopted run inherits the original
    /// timeout deadline instead of restarting the 120 s clock.
    var ageSeconds: TimeInterval {
        Date().timeIntervalSince(startedAt)
    }

    func addFinishHandler(_ handler: @escaping (Outcome) -> Void) {
        let outcome = withState { state -> Outcome? in
            if let outcome = state.outcome { return outcome }
            state.finishHandlers.append(handler)
            return nil
        }
        if let outcome {
            DispatchQueue.main.async { handler(outcome) }
        }
    }

    func addStopHandler(_ handler: @escaping (StopReason) -> Void) {
        let reason = withState { state -> StopReason? in
            if let reason = state.stopReason { return reason }
            state.stopHandlers.append(handler)
            return nil
        }
        if let reason {
            DispatchQueue.main.async { handler(reason) }
        }
    }

    func launch() throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readAvailable(from: handle, isStdout: true)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readAvailable(from: handle, isStdout: false)
        }
        process.terminationHandler = { [weak self] proc in
            self?.processDidExit(status: proc.terminationStatus,
                                 bySignal: proc.terminationReason == .uncaughtSignal)
        }
        do {
            try process.run()
        } catch {
            clearHandlers()
            throw error
        }
    }

    /// First stop request wins. A process that already exited naturally
    /// keeps its own outcome even if its pipes are still draining.
    func requestStop(_ reason: StopReason) {
        let handlers = withState { state -> [(StopReason) -> Void]? in
            guard state.stopReason == nil, !state.processExited,
                  state.outcome == nil else { return nil }
            state.stopReason = reason
            return state.stopHandlers
        }
        guard let handlers else { return }
        if process.isRunning {
            process.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + Self.killGraceSeconds) { [weak self] in
            self?.forceKill()
        }
        if !handlers.isEmpty {
            DispatchQueue.main.async {
                handlers.forEach { $0(reason) }
            }
        }
    }

    func forceKill() {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func readAvailable(from handle: FileHandle, isStdout: Bool) {
        let data = handle.availableData
        if data.isEmpty {
            handle.readabilityHandler = nil
            withState { state in
                if isStdout { state.stdoutEOF = true } else { state.stderrEOF = true }
            }
            maybeFinish()
            return
        }
        withState { state in
            if isStdout {
                if state.stdout.count >= Self.stdoutCap {
                    state.stdoutTruncated = true
                } else {
                    let kept = data.prefix(Self.stdoutCap - state.stdout.count)
                    state.stdout.append(kept)
                    if kept.count < data.count { state.stdoutTruncated = true }
                }
            } else {
                if state.stderr.count >= Self.stderrCap {
                    state.stderrTruncated = true
                } else {
                    let kept = data.prefix(Self.stderrCap - state.stderr.count)
                    state.stderr.append(kept)
                    if kept.count < data.count { state.stderrTruncated = true }
                }
            }
        }
    }

    private func processDidExit(status: Int32, bySignal: Bool) {
        withState { state in
            state.processExited = true
            state.terminationStatus = status
            state.terminatedBySignal = bySignal
        }
        // EOF normally follows immediately; the deadline only guards a
        // descendant inheriting (and holding open) a pipe.
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + Self.drainDeadlineSeconds) { [weak self] in
            self?.maybeFinish(force: true)
        }
        maybeFinish()
    }

    private func maybeFinish(force: Bool = false) {
        let delivery = withState { state -> (Outcome, [(Outcome) -> Void])? in
            guard state.outcome == nil, state.processExited,
                  force || (state.stdoutEOF && state.stderrEOF) else { return nil }
            let outcome = Outcome(stopReason: state.stopReason,
                                  terminationStatus: state.terminationStatus,
                                  terminatedBySignal: state.terminatedBySignal,
                                  stdout: state.stdout,
                                  stdoutTruncated: state.stdoutTruncated,
                                  stderr: state.stderr,
                                  stderrTruncated: state.stderrTruncated)
            state.outcome = outcome
            let handlers = state.finishHandlers
            state.finishHandlers = []
            state.stopHandlers = []
            return (outcome, handlers)
        }
        guard let (outcome, handlers) = delivery else { return }
        clearHandlers()
        DispatchQueue.main.async {
            handlers.forEach { $0(outcome) }
        }
    }

    private func clearHandlers() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
    }
}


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
    private var lastAccessibilityValue: String?
    private var lastAccessibilityHelp: String?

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

    /// Refresh ticks must not rewrite unchanged accessibility
    /// strings under the cursor; only real changes are written.
    func setAccessibilityValueIfChanged(_ value: String) {
        guard value != lastAccessibilityValue else { return }
        lastAccessibilityValue = value
        setAccessibilityValue(value)
    }

    func setAccessibilityHelpIfChanged(_ help: String?) {
        guard help != lastAccessibilityHelp else { return }
        lastAccessibilityHelp = help
        setAccessibilityHelp(help)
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
        if speedResultLabel.accessibilityLabel() != spoken {
            speedResultLabel.setAccessibilityLabel(spoken)
        }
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

// MARK: - 3. Disk detail view (Usage + purgeable, Live I/O + session, NVMe SMART)

final class DiskDetailView: NSView {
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

    private let smartTitleLabel: NSTextField
    private let smartStatusLabel: NSTextField
    private let smartWrittenLabel: NSTextField
    private let smartReadLabel: NSTextField
    private let smartTempLabel: NSTextField
    private let smartWearLabel: NSTextField
    private let smartSpareLabel: NSTextField
    private let smartMediaLabel: NSTextField
    private let smartCyclesLabel: NSTextField
    private let smartHoursLabel: NSTextField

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
        ioChart.autoScaleFloor = 1_048_576.0 // 1 MB/s floor
        ioChart.primaryLabel = "Read"
        ioChart.secondaryLabel = "Write"
        ioChart.spanLabel = "2m"
        ioChart.accessibilityBaseLabel = "Disk I/O history, all physical drives"
        ioTitleLabel = makeSectionTitle("Live activity")
        ioTitleLabel.setAccessibilityLabel("Live activity, all physical drives")

        let (sessRow, sessLbl) = makeKeyValueRow(key: "Session (all drives)", value: "N/A", width: width)
        sessionIOLabel = sessLbl

        smartTitleLabel = makeSectionTitle("SMART · Internal SSD")
        let (statusRow, statusLbl) = makeKeyValueRow(key: "Status", value: "--", width: width)
        let (writtenRow, writtenLbl) = makeKeyValueRow(key: "Total written", value: "--", width: width)
        let (readRow, readLbl) = makeKeyValueRow(key: "Total read", value: "--", width: width)
        let (tempRow, tempLbl) = makeKeyValueRow(key: "Temperature", value: "--", width: width)
        let (wearRow, wearLbl) = makeKeyValueRow(key: "Wear remaining", value: "--", width: width)
        let (spareRow, spareLbl) = makeKeyValueRow(key: "Available spare", value: "--", width: width)
        let (mediaRow, mediaLbl) = makeKeyValueRow(key: "Media errors", value: "--", width: width)
        let (cyclesRow, cyclesLbl) = makeKeyValueRow(key: "Power cycles", value: "--", width: width)
        let (hoursRow, hoursLbl) = makeKeyValueRow(key: "Power on hours", value: "--", width: width)
        smartStatusLabel = statusLbl
        smartWrittenLabel = writtenLbl
        smartReadLabel = readLbl
        smartTempLabel = tempLbl
        smartWearLabel = wearLbl
        smartSpareLabel = spareLbl
        smartMediaLabel = mediaLbl
        smartCyclesLabel = cyclesLbl
        smartHoursLabel = hoursLbl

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

        let stack = makeStack(
            [volHeader, usageBar, pctRow, subRow, makeDetailDivider(width: width),
             ioTitleLabel, ioRates, ioChart, sessRow, makeDetailDivider(width: width),
             smartTitleLabel, statusRow, writtenRow, readRow, tempRow, wearRow,
             spareRow, mediaRow, cyclesRow, hoursRow],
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
        usageBar.setAccessibilityHelpIfChanged(m.diskAvailable ? nil : "Root volume statistics unavailable")
        usageBar.fillColor = m.diskAvailable ? Theme.diskUsageColor(percent: m.diskPercent) : Theme.secondaryText
        usedPctLabel.setText(m.diskAvailable ? format("%.0f%% used", m.diskPercent) : "N/A")
        availLabel.setText(m.diskAvailable ? format("%.0f GB available", m.diskFreeGB) : "N/A")
        usedTotalLabel.setText(m.diskAvailable
            ? format("%.0f GB / %.0f GB", m.diskUsedGB, m.diskTotalGB) : "N/A")
        purgeableLabel.setText(m.diskAvailable && m.diskPurgeableAvailable
            ? format("%.1f GB purgeable", m.diskPurgeableGB)
            : "Purgeable N/A")

        // Rate N/A is distinct from a measured 0 B/s; the title names
        // the proven reason (new baseline, drive-set change, counter
        // reset, sample interval, or a failed drive scan) while session
        // totals stay valid whenever the enumeration itself succeeded.
        readRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskReadBps) : "N/A")
        writeRateLabel.setText(m.diskIORateAvailable ? formatRate(m.diskWriteBps) : "N/A")
        let ioReason = diskIOUnavailableLabel(m.diskIOUnavailableReason)
        if m.diskIORateAvailable {
            // Visible title stays short; the all-drives scope lives
            // in the accessibility label, the chart's base label,
            // and the Session (all drives) row below.
            ioTitleLabel.setText("Live activity")
            ioTitleLabel.setAccessibilityLabelIfChanged(
                "Live activity, all physical drives")
            readRateLabel.setAccessibilityHelpIfChanged(nil)
            writeRateLabel.setAccessibilityHelpIfChanged(nil)
        } else if m.diskIOAvailable {
            ioTitleLabel.setText("Live activity · rate N/A")
            ioTitleLabel.setAccessibilityLabelIfChanged(
                "Live activity, all physical drives, rate unavailable: \(ioReason)")
            readRateLabel.setAccessibilityHelpIfChanged("Rate unavailable: \(ioReason)")
            writeRateLabel.setAccessibilityHelpIfChanged("Rate unavailable: \(ioReason)")
        } else {
            ioTitleLabel.setText("Live activity unavailable")
            ioTitleLabel.setAccessibilityLabelIfChanged(
                "Live activity unavailable: \(ioReason)")
            readRateLabel.setAccessibilityHelpIfChanged("Disk I/O unavailable: \(ioReason)")
            writeRateLabel.setAccessibilityHelpIfChanged("Disk I/O unavailable: \(ioReason)")
        }
        ioChart.update(primary: m.diskReadPoints, secondary: m.diskWritePoints)
        sessionIOLabel.setText(m.diskIOAvailable
            ? "↓ \(formatBytes(m.diskSessionReadBytes))   ↑ \(formatBytes(m.diskSessionWriteBytes))"
            : "Unavailable (\(ioReason))")

        let model = m.smartModelText
        // Short visible title: model suffix only (APPLE SSD prefix
        // dropped). Full scope + model stay in the accessibility
        // label and accessibility help.
        let shortModel = model.hasPrefix("APPLE SSD ")
            ? String(model.dropFirst("APPLE SSD ".count)) : model
        smartTitleLabel.setText(shortModel.isEmpty
            ? "SMART · Internal SSD"
            : "SMART · \(shortModel.count > 20 ? String(shortModel.prefix(19)) + "…" : shortModel)")
        smartTitleLabel.setAccessibilityLabelIfChanged(model.isEmpty
            ? "SMART, internal SSD"
            : "SMART, internal SSD, \(model)")
        smartTitleLabel.setAccessibilityHelpIfChanged(model.isEmpty
            ? "SMART is bound to the internal SSD only"
            : "Internal SSD · \(model)")
        if m.hasSmart {
            smartStatusLabel.setAccessibilityHelpIfChanged(nil)
            if m.smartStatusOK {
                smartStatusLabel.setText("OK")
            } else if m.smartCriticalWarning != 0 {
                smartStatusLabel.setText(format("Warning · critical 0x%02X", UInt32(m.smartCriticalWarning)))
            } else {
                smartStatusLabel.setText("Warning")
            }
            smartStatusLabel.setColor(m.smartStatusOK ? Theme.good : Theme.hot)
            smartWrittenLabel.setText(format("%.2f TB", m.smartTotalWrittenTB))
            smartReadLabel.setText(format("%.2f TB", m.smartTotalReadTB))
            smartTempLabel.setText(m.smartTempAvailable
                ? "\(m.smartTempC) °C" : "--")
            smartWearLabel.setText("\(m.smartWearRemainingPercent)% · \(m.smartPercentageUsed)% used")
            smartSpareLabel.setText("\(m.smartAvailableSparePercent)% · threshold \(m.smartAvailableSpareThresholdPercent)%")
            smartMediaLabel.setText("\(m.smartMediaErrors)")
            smartCyclesLabel.setText("\(m.smartPowerCycles)")
            smartHoursLabel.setText("\(m.smartPowerOnHours) h")
        } else {
            // Proven search/read distinction from the sampler, not a
            // generic Unavailable: no internal candidate, ambiguous
            // internal drives, search failure, or SMART read failure.
            smartStatusLabel.setText(smartUnavailableLabel(m.smartUnavailableReason))
            smartStatusLabel.setAccessibilityHelpIfChanged("SMART is bound to the internal SSD only")
            smartStatusLabel.setColor(Theme.secondaryText)
            smartWrittenLabel.setText("--")
            smartReadLabel.setText("--")
            smartTempLabel.setText("--")
            smartWearLabel.setText("--")
            smartSpareLabel.setText("--")
            smartMediaLabel.setText("--")
            smartCyclesLabel.setText("--")
            smartHoursLabel.setText("--")
        }
    }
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
        if powerChart.accessibilityLabel() != powerChartLabel {
            powerChart.setAccessibilityLabel(powerChartLabel)
        }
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
            ? format("%.2f W", m.socPackagePowerW) : "--")
        cpuPowerLabel.setText(m.hasCPUPower
            ? format("%.2f W", m.cpuPowerW) : "--")
        gpuPowerLabel.setText(m.hasGPUPower
            ? format("%.2f W", m.gpuPowerW) : "--")
        anePowerLabel.setText(m.hasANEPower
            ? format("%.2f W", m.anePowerW) : "--")
        dramPowerLabel.setText(m.hasDRAMPower
            ? format("%.2f W", m.dramPowerW) : "--")
        let otherW = m.hasSoCBreakdown
            ? socOtherPowerW(packageW: m.socPackagePowerW,
                             cpuW: m.cpuPowerW, gpuW: m.gpuPowerW,
                             aneW: m.anePowerW, dramW: m.dramPowerW)
            : nil
        otherPowerLabel.setText(otherW.map { format("%.2f W", $0) } ?? "--")

        adapterSublabel.setText(m.adapterPowerLabel)
        adapterValueLabel.setAccessibilityHelpIfChanged(m.hasAdapterPower ? nil
            : "No positive adapter reading; plug state unknown")
        adapterIcon.setTint(Theme.secondaryText)
        if m.hasAdapterPower {
            adapterValueLabel.setText(format("%.1f W", m.adapterPowerW))
        } else {
            adapterValueLabel.setText("--")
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
            if row.accessibilityValue() as? String != spokenValue {
                row.setAccessibilityValue(spokenValue)
            }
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
            fanValueLabel.setText("--")
            fanValueLabel.setAccessibilityHelpIfChanged("Fan reading unavailable")
        }

        let thermal = Theme.thermalStatus(thermalState)
        thermalValueLabel.setText(thermal.label)
        thermalValueLabel.setColor(thermal.color)
    }
}
