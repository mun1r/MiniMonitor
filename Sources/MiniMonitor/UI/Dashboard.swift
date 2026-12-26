import AppKit

// MARK: - Super-compact overview + 5 clickable detail pages

final class DashboardViewController: NSViewController {
    var onOpenActivityMonitor: (() -> Void)?
    var onPageChanged: ((DetailPage) -> Void)?
    var onLayoutChanged: (() -> Void)?

    private(set) var currentPage: DetailPage = .overview

    private let innerWidth: CGFloat = 286

    private var scrollView: NSScrollView!
    private var docView: FlippedView!
    private var headerStack: NSStackView!
    private var footerStack: NSStackView!
    private var accessibilityObserver: NSObjectProtocol?
    private var overviewHeaderLeft: NSStackView!
    private var detailHeaderLeft: NSStackView!
    private var detailTitleLabel: NSTextField!
    private var backButton: HoverButton!
    private var cpuSection: ClickableSectionView!
    private var memorySection: ClickableSectionView!
    private var networkSection: ClickableSectionView!
    private var storageSection: ClickableSectionView!
    private var powerSection: ClickableSectionView!
    private var overviewBody: NSStackView!
    private var detailContainer: NSStackView!
    private var lastSnapshot: MMMonitorSnapshot?

    private var cpuDetailView: CPUDetailView?
    private var memoryDetailView: MemoryDetailView?
    private var memoryProcessesDetailView: MemoryProcessesDetailView?
    private var networkDetailView: NetworkDetailView?
    private var diskDetailView: DiskDetailView?
    private var powerDetailView: PowerDetailView?

    // Compact overview rows
    private var cpuValueLabel: NSTextField!
    private var cpuChart: SparklineView!

    private var memValueLabel: NSTextField!
    private var memChart: SparklineView!

    private var netValueLabel: NSTextField!

    private var diskValueLabel: NSTextField!
    private var diskBar: PillBarView!

    private var powerIcon: NSImageView!
    private var powerValueLabel: NSTextField!

    private var verticalScrollingEnabled: Bool?
    private var focusModalityMonitor: Any?
    private var focusTransferGeneration = 0

    init() {
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Full uncapped height: sticky header + scrollable body + sticky
    /// footer, with the same 9/10 pt outer padding and 6 pt gaps the
    /// single-scroll layout used. AppDelegate caps this at the screen's
    /// visible height; only the body scrolls when capped.
    var preferredContentSizeForPopover: NSSize {
        if !isViewLoaded { _ = view }
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let headerHeight = ceil(headerStack.fittingSize.height)
        // Measure the page's own content view, not the container:
        // the container can retain the previous (taller) page's
        // frame height, which left short pages such as Network in
        // a tall popover with empty space above the footer. Page
        // changes resize once here; refresh ticks still only grow
        // the applied height (stablePopoverHeight), so this cannot
        // reintroduce per-refresh jitter.
        let visibleBody: NSView? = currentPage == .overview
            ? overviewBody
            : detailContainer.arrangedSubviews.first
        visibleBody?.needsLayout = true
        visibleBody?.layoutSubtreeIfNeeded()
        let bodyHeight = ceil(visibleBody?.fittingSize.height ?? 0)
        if docView.frame.height != bodyHeight {
            docView.setFrameSize(NSSize(width: innerWidth + 32,
                                        height: bodyHeight))
        }
        let footerHeight = ceil(footerStack.fittingSize.height)
        return NSSize(width: innerWidth + 32,
                      height: 9 + headerHeight + 6 + bodyHeight + 6
                          + footerHeight + 10)
    }

    func setVerticalScrollingEnabled(_ enabled: Bool) {
        guard isViewLoaded, let scrollView else { return }
        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
        }
        if scrollView.hasVerticalScroller != enabled {
            scrollView.hasVerticalScroller = enabled
        }
        scrollView.verticalScrollElasticity = enabled ? .automatic : .none
        // Only a real transition back to fitting content resets the
        // scroll position. This runs on every refresh measurement;
        // forcing scroll-to-zero each time fought the clip view and
        // could shift the body under the cursor.
        if verticalScrollingEnabled != enabled {
            verticalScrollingEnabled = enabled
            if !enabled {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
    }

    // MARK: Layout

    override func loadView() {
        // Plain transparent root view: NSPopover already provides its own
        // vibrant/Liquid Glass background across both the arrow and body.
        // Nesting a second NSVisualEffectView here double-blends the body
        // and creates a visible color seam at the base of the arrow.
        let root = NSView(frame: NSRect(x: 0, y: 0, width: innerWidth + 32, height: 280))

        // Header (Overview vs Detail with Back button)
        overviewHeaderLeft = makeStack(
            [Symbol.iconView(name: "waveform.path.ecg", color: .labelColor, size: 14.5),
             makeLabel("MiniMonitor", font: .systemFont(ofSize: 14.5, weight: .semibold))],
            orientation: .horizontal, alignment: .centerY, spacing: 6)

        backButton = HoverButton(
            title: "Back",
            image: Symbol.image(name: "chevron.left", size: 11, weight: .semibold) ?? NSImage(),
            target: self,
            action: #selector(backClicked))
        backButton.isBordered = false
        backButton.imagePosition = .imageLeading
        backButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        backButton.horizontalPadding = 8
        backButton.verticalPadding = 4
        backButton.contentTintColor = .labelColor
        backButton.setAccessibilityHelp("Back to overview, Command left bracket")

        detailTitleLabel = makeLabel("CPU", font: .systemFont(ofSize: 14, weight: .semibold))
        detailHeaderLeft = makeStack([backButton, detailTitleLabel],
                                     orientation: .horizontal, alignment: .centerY, spacing: 8)
        detailHeaderLeft.isHidden = true

        let headerRow = makeRow([overviewHeaderLeft, detailHeaderLeft, NSView()],
                                width: innerWidth)

        // CPU and Memory are independent rows with matching trailing
        // sparklines/chevrons, and each has its own accessible action.
        let sparklineContentWidth = innerWidth - 14
        let cpuLine = compactSparklineLine(icon: "cpu", color: Theme.cpu, title: "CPU",
                                           value: "N/A", width: sparklineContentWidth,
                                           valueLabel: &cpuValueLabel, chart: &cpuChart)
        cpuSection = ClickableSectionView(
            content: makeRow([cpuLine, makeChevron()], width: innerWidth, spacing: 6)
        ) { [weak self] in
            self?.showPage(.cpu)
        }
        cpuSection.setAccessibilityLabel("CPU details")
        cpuSection.setAccessibilityHelp("Opens CPU usage, per-core usage, load average, and top CPU processes")
        cpuSection.setAccessibilityValueIfChanged("CPU usage unavailable")

        let memLine = compactSparklineLine(icon: "memorychip", color: Theme.memory, title: "Memory",
                                           value: "N/A", width: sparklineContentWidth,
                                           valueLabel: &memValueLabel, chart: &memChart)
        memorySection = ClickableSectionView(
            content: makeRow([memLine, makeChevron()], width: innerWidth, spacing: 6)
        ) { [weak self] in
            self?.showPage(.memory)
        }
        memorySection.setAccessibilityLabel("Memory details")
        memorySection.setAccessibilityHelp("Opens memory pressure, physical memory, memory usage, and swap details")
        memorySection.setAccessibilityValueIfChanged("Memory status unavailable")

        // One-line Network row
        let netIcon = Symbol.iconView(name: "globe", color: Theme.network, size: 13)
        let netTitle = makeLabel("Network", font: .systemFont(ofSize: 12.5, weight: .medium))
        netTitle.translatesAutoresizingMaskIntoConstraints = false
        netTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        netValueLabel = makeLabel("N/A · new baseline", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        let netLeft = makeStack([netIcon, netTitle, netValueLabel],
                                orientation: .horizontal, alignment: .centerY, spacing: 6)
        networkSection = ClickableSectionView(content: makeRow([netLeft, NSView(), makeChevron()], width: innerWidth)) { [weak self] in
            self?.showPage(.network)
        }
        networkSection.setAccessibilityLabel("Network details")
        networkSection.setAccessibilityHelp("Opens network throughput, addresses, and speed test")
        networkSection.setAccessibilityValueIfChanged("Network status unavailable")

        // Compact Storage row (available GB + inline pill bar) -> Disk detail
        let diskIcon = Symbol.iconView(name: "internaldrive", color: Theme.storage, size: 13)
        let diskTitle = makeLabel("Storage", font: .systemFont(ofSize: 12.5, weight: .medium))
        diskTitle.translatesAutoresizingMaskIntoConstraints = false
        diskTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        diskValueLabel = makeLabel("N/A", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        let diskLeft = makeStack([diskIcon, diskTitle, diskValueLabel],
                                 orientation: .horizontal, alignment: .centerY, spacing: 6)

        diskBar = PillBarView()
        diskBar.fillColor = Theme.storage
        diskBar.setAccessibilityLabel("Storage usage")
        diskBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            diskBar.widthAnchor.constraint(equalToConstant: 64),
            diskBar.heightAnchor.constraint(equalToConstant: 6),
        ])
        let diskRight = makeStack([diskBar, makeChevron()], orientation: .horizontal, alignment: .centerY, spacing: 6)
        storageSection = ClickableSectionView(content: makeRow([diskLeft, NSView(), diskRight], width: innerWidth)) { [weak self] in
            self?.showPage(.disk)
        }
        storageSection.setAccessibilityLabel("Storage details")
        storageSection.setAccessibilityHelp("Opens storage usage, disk activity, and internal SSD SMART details")
        storageSection.setAccessibilityValueIfChanged("Storage status unavailable")

        // One-line Thermal & Power row -> Thermal & Power detail
        let thermalState = ProcessInfo.processInfo.thermalState
        let initialThermalState = Theme.thermalStatus(thermalState)
        powerIcon = Symbol.iconView(name: "thermometer.medium", color: initialThermalState.color, size: 13)
        let powerTitle = makeLabel("Thermal", font: .systemFont(ofSize: 12.5, weight: .medium))
        powerTitle.translatesAutoresizingMaskIntoConstraints = false
        powerTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        powerValueLabel = makeLabel(
            overviewThermalPowerText(thermalLabel: initialThermalState.label,
                                     powerAvailable: false, powerLabel: "", wattsText: "-- W"),
            font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            color: thermalState == .nominal ? .labelColor : initialThermalState.color)
        let powerLeft = makeStack([powerIcon, powerTitle, powerValueLabel],
                                  orientation: .horizontal, alignment: .centerY, spacing: 6)
        powerSection = ClickableSectionView(content: makeRow([powerLeft, NSView(), makeChevron()], width: innerWidth)) { [weak self] in
            self?.showPage(.power)
        }
        powerSection.setAccessibilityLabel("Thermal and power details")
        powerSection.setAccessibilityHelp("Opens macOS thermal state and power details")
        powerSection.setAccessibilityValueIfChanged("Thermal state \(initialThermalState.label), power unavailable")

        // Footer
        let activityButton = HoverButton(
            title: "Activity Monitor",
            image: Symbol.image(name: "arrow.up.right.square", size: 12, weight: .regular) ?? NSImage(),
            target: self,
            action: #selector(activityMonitorClicked))
        activityButton.isBordered = false
        activityButton.imagePosition = .imageLeading
        activityButton.font = .systemFont(ofSize: 11.5)
        activityButton.horizontalPadding = 8
        activityButton.verticalPadding = 4
        activityButton.contentTintColor = .labelColor
        activityButton.setAccessibilityHelp("Open Activity Monitor")

        let quitButton = HoverButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quitButton.isBordered = false
        quitButton.font = .systemFont(ofSize: 11.5)
        quitButton.horizontalPadding = 8
        quitButton.verticalPadding = 4
        quitButton.contentTintColor = .labelColor
        quitButton.setAccessibilityHelp("Quit MiniMonitor")

        let footerRow = makeRow([activityButton, NSView(), quitButton], width: innerWidth)
        let footerDivider = makeDivider()

        overviewBody = makeStack(
            [cpuSection,
             makeDivider(), memorySection,
             makeDivider(), networkSection,
             makeDivider(), storageSection,
             makeDivider(), powerSection],
            orientation: .vertical, alignment: .leading, spacing: 4)
        overviewBody.translatesAutoresizingMaskIntoConstraints = false

        detailContainer = makeStack([], orientation: .vertical, alignment: .leading, spacing: 0)
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.isHidden = true

        // Sticky chrome: header (Back/title) and footer
        // (Activity Monitor/Quit) live outside the scroll view so they
        // remain visible on short displays; only the page body scrolls.
        // Spacing/padding match the former single-scroll layout, so the
        // fitted height is unchanged when everything fits.
        headerStack = makeStack([headerRow, makeDivider()],
                                orientation: .vertical, alignment: .leading,
                                spacing: 6)
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = makeStack([overviewBody, detailContainer],
                                  orientation: .vertical, alignment: .leading,
                                  spacing: 0)
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        footerStack = makeStack([footerDivider, footerRow],
                                orientation: .vertical, alignment: .leading,
                                spacing: 8)
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: doc.topAnchor),
            bodyStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor,
                                               constant: 16),
            bodyStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor,
                                                constant: -16),
            bodyStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        docView = doc

        let sv = NSScrollView()
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.scrollerStyle = .overlay
        sv.hasVerticalScroller = false
        sv.verticalScrollElasticity = .none
        sv.autohidesScrollers = true
        sv.hasHorizontalScroller = false
        sv.automaticallyAdjustsContentInsets = false
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.documentView = doc
        // The scroll view is the one flexible-height region; header and
        // footer keep their fitting heights when the popover is capped.
        sv.setContentCompressionResistancePriority(.defaultLow,
                                                  for: .vertical)
        scrollView = sv
        headerStack.setContentCompressionResistancePriority(.required,
                                                            for: .vertical)
        footerStack.setContentCompressionResistancePriority(.required,
                                                            for: .vertical)

        root.addSubview(headerStack)
        root.addSubview(sv)
        root.addSubview(footerStack)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: root.topAnchor,
                                             constant: 9),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor,
                                                 constant: 16),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor,
                                                  constant: -16),
            sv.topAnchor.constraint(equalTo: headerStack.bottomAnchor,
                                    constant: 6),
            sv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerStack.topAnchor.constraint(equalTo: sv.bottomAnchor,
                                             constant: 6),
            footerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor,
                                                 constant: 16),
            footerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor,
                                                  constant: -16),
            footerStack.bottomAnchor.constraint(equalTo: root.bottomAnchor,
                                                constant: -10),
            doc.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor),
        ])

        view = root
    }

    private func makeDivider() -> HairlineView {
        let line = HairlineView()
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: innerWidth),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
        return line
    }

    private func compactSparklineLine(icon: String,
                                      color: NSColor,
                                      title: String,
                                      value: String,
                                      width: CGFloat,
                                      valueLabel: inout NSTextField!,
                                      chart: inout SparklineView!) -> NSView {
        let iconView = Symbol.iconView(name: icon, color: color, size: 13)
        let titleLabel = makeLabel(title, font: .systemFont(ofSize: 12.5, weight: .medium))
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.widthAnchor.constraint(equalToConstant: 56).isActive = true

        let valField = makeLabel(value, font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold))
        let left = makeStack([iconView, titleLabel, valField],
                             orientation: .horizontal, alignment: .centerY, spacing: 6)

        let sparkline = SparklineView()
        sparkline.lineColor = color
        sparkline.showsAreaFill = false
        sparkline.showsBackground = false
        sparkline.spanLabel = nil
        sparkline.setAccessibilityLabel("\(title) history")
        sparkline.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sparkline.widthAnchor.constraint(equalToConstant: 64),
            sparkline.heightAnchor.constraint(equalToConstant: 18),
        ])

        valueLabel = valField
        chart = sparkline

        return makeRow([left, NSView(), sparkline], width: width)
    }

    // MARK: Actions & Navigation

    override func viewDidAppear() {
        super.viewDidAppear()
        // Opening the popover with the mouse must not leave a blue focus
        // box on AppKit's initial first responder. Start with no control
        // focused and non-keyboard modality; the first Tab then enters
        // the key-view loop at the first section (or Back on detail pages)
        // and makes the ring visible.
        KeyboardFocusVisibility.isKeyboard = false
        installFocusModalityMonitor()
        installAccessibilityObserver()
        refreshAccessibilityDisplay()
        if let window = view.window {
            window.autorecalculatesKeyViewLoop = true
            window.initialFirstResponder = currentPage == .overview
                ? cpuSection : backButton
            window.recalculateKeyViewLoop()
            window.makeFirstResponder(nil)
        }
    }

    override func viewDidDisappear() {
        if let focusModalityMonitor {
            NSEvent.removeMonitor(focusModalityMonitor)
            self.focusModalityMonitor = nil
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter
                .removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
        super.viewDidDisappear()
    }

    /// React to Increase Contrast / Differentiate Without Color changes
    /// while the popover is open. The notification is posted on the
    /// workspace notification center (Apple NSWorkspace docs); the
    /// handler only redraws and refreshes pattern-aware chart labels,
    /// it never changes layout or focus.
    private func installAccessibilityObserver() {
        guard accessibilityObserver == nil else { return }
        accessibilityObserver = NSWorkspace.shared.notificationCenter
            .addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                         object: nil, queue: .main) { [weak self] _ in
                self?.refreshAccessibilityDisplay()
            }
    }

    private func refreshAccessibilityDisplay() {
        guard isViewLoaded else { return }
        func refresh(_ view: NSView) {
            if let dual = view as? DualSparklineView {
                dual.refreshAccessibilityDisplay()
            }
            if let hairline = view as? HairlineView {
                hairline.refreshAccessibilityDisplay()
            }
            if let pressable = view as? PressableView {
                pressable.refreshAccessibilityDisplay()
            }
            if let hover = view as? HoverButton {
                hover.refreshAccessibilityDisplay()
            }
            if let copyIP = view as? CopyIPControl {
                copyIP.refreshAccessibilityDisplay()
            }
            view.needsDisplay = true
            for subview in view.subviews { refresh(subview) }
        }
        refresh(view)
    }

    /// Re-fire the current page callback after the popover is shown, so
    /// a restored Disk page samples SMART/I/O immediately instead of
    /// waiting for the next timer tick. No-op for other pages.
    func requestCurrentPageRefresh() {
        if currentPage == .disk {
            onPageChanged?(.disk)
        }
    }

    /// Focus rings are focus-visible only: keyboard input shows them,
    /// mouse input hides them. The modality is shared so programmatic
    /// focus transfer after keyboard activation (section -> Back,
    /// Back -> section) keeps the ring, while the same transfer after
    /// a mouse click does not suddenly draw one. VoiceOver press sets
    /// non-keyboard modality in `PressableView.accessibilityPerformPress()`.
    private func installFocusModalityMonitor() {
        guard focusModalityMonitor == nil else { return }
        focusModalityMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, event.window === self.view.window else { return event }
            KeyboardFocusVisibility.isKeyboard = event.type == .keyDown
            if event.type == .keyDown, event.keyCode == 48 {
                // Tab after a programmatic transfer was scheduled:
                // the user is navigating, do not steal focus back.
                self.focusTransferGeneration += 1
            }
            self.refreshFocusRingVisibility()
            let flags = event.modifierFlags
            if event.type == .keyDown,
               self.currentPage != .overview,
               isBackShortcut(command: flags.contains(.command),
                              shift: flags.contains(.shift),
                              option: flags.contains(.option),
                              control: flags.contains(.control),
                              characters: event.charactersIgnoringModifiers) {
                self.showPage(self.currentPage.parentPage)
                return nil
            }
            return event
        }
    }

    private func refreshFocusRingVisibility() {
        guard let focused = view.window?.firstResponder as? NSView else { return }
        if let pressable = focused as? PressableView {
            pressable.refreshFocusRing()
        } else if let button = focused as? HoverButton {
            button.refreshFocusRing()
        } else {
            focused.needsDisplay = true
        }
    }

    @objc private func backClicked() {
        showPage(currentPage.parentPage)
    }

    @objc private func activityMonitorClicked() {
        onOpenActivityMonitor?()
    }

    func showPage(_ page: DetailPage) {
        guard page != currentPage else { return }
        let previousPage = currentPage
        let isOverview = (page == .overview)

        // If keyboard focus is inside the side being hidden (or a detail
        // view being swapped out), move it to the corresponding visible
        // navigation control rather than leaving first responder detached.
        let focusedView = view.window?.firstResponder as? NSView
        let focusWillHide: Bool
        if let focusedView {
            focusWillHide = isOverview
                ? focusedView.isDescendant(of: detailHeaderLeft)
                    || focusedView.isDescendant(of: detailContainer)
                : previousPage == .overview
                    ? focusedView.isDescendant(of: overviewHeaderLeft)
                        || focusedView.isDescendant(of: overviewBody)
                    : focusedView.isDescendant(of: detailContainer)
        } else {
            focusWillHide = false
        }

        currentPage = page
        overviewHeaderLeft.isHidden = !isOverview
        detailHeaderLeft.isHidden = isOverview
        detailTitleLabel.setText(page.title)
        backButton.setAccessibilityHelpIfChanged(
            page == .memoryProcesses
                ? "Back to Memory, Command left bracket"
                : "Back to overview, Command left bracket")

        overviewBody.isHidden = !isOverview
        detailContainer.isHidden = isOverview

        if !isOverview {
            for sub in detailContainer.arrangedSubviews {
                detailContainer.removeArrangedSubview(sub)
                sub.removeFromSuperview()
            }
            let detailView: NSView
            switch page {
            case .cpu:
                let v = cpuDetailView ?? CPUDetailView(width: innerWidth)
                cpuDetailView = v
                detailView = v
            case .memory:
                let v = memoryDetailView ?? MemoryDetailView(width: innerWidth)
                v.onOpenTopProcesses = { [weak self] in self?.showPage(.memoryProcesses) }
                memoryDetailView = v
                detailView = v
            case .memoryProcesses:
                let v = memoryProcessesDetailView ?? MemoryProcessesDetailView(width: innerWidth)
                memoryProcessesDetailView = v
                detailView = v
            case .network:
                let v = networkDetailView ?? NetworkDetailView(width: innerWidth)
                v.onLayoutChanged = { [weak self] in self?.onLayoutChanged?() }
                networkDetailView = v
                detailView = v
            case .disk:
                let v = diskDetailView ?? DiskDetailView(width: innerWidth)
                v.onLayoutChanged = { [weak self] in self?.onLayoutChanged?() }
                diskDetailView = v
                detailView = v
            case .power:
                let v = powerDetailView ?? PowerDetailView(width: innerWidth)
                powerDetailView = v
                detailView = v
            case .overview:
                return
            }
            detailContainer.addArrangedSubview(detailView)
        }

        if let snap = lastSnapshot {
            update(with: snap)
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        onPageChanged?(page)
        onLayoutChanged?()
        view.window?.recalculateKeyViewLoop()

        if focusWillHide {
            let target: NSView
            if isOverview {
                switch previousPage {
                case .cpu: target = cpuSection
                case .memory, .memoryProcesses: target = memorySection
                case .network: target = networkSection
                case .disk: target = storageSection
                case .power: target = powerSection
                case .overview: target = cpuSection
                }
            } else if previousPage == .memoryProcesses && page == .memory {
                target = memoryDetailView?.pressureControl ?? backButton
            } else {
                target = backButton
            }
            let generation = focusTransferGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentPage == page,
                      self.focusTransferGeneration == generation,
                      let window = self.view.window else { return }
                window.makeFirstResponder(target)
            }
        }
    }

    // MARK: Update

    func update(with snapshot: MMMonitorSnapshot) {
        if !isViewLoaded { _ = view }
        lastSnapshot = snapshot
        let m = snapshot

        switch currentPage {
        case .cpu:
            cpuDetailView?.update(with: m)
            return
        case .memory:
            memoryDetailView?.update(with: m)
            return
        case .memoryProcesses:
            memoryProcessesDetailView?.update(with: m)
            return
        case .network:
            networkDetailView?.update(with: m)
            return
        case .disk:
            diskDetailView?.update(with: m)
            return
        case .power:
            powerDetailView?.update(with: m)
            return
        case .overview:
            break
        }

        // CPU
        let cpuText = m.cpuAvailable ? percentText(m.cpuUsage, detail: false) : "N/A"
        cpuValueLabel.setText(cpuText)
        cpuChart.update(values: m.cpuPoints)
        cpuSection.setAccessibilityValueIfChanged(m.cpuAvailable ? "CPU usage \(cpuText)" : "CPU counters unavailable")

        // Memory
        let pressure = m.memoryPressureText
        memValueLabel.setText(m.memoryAvailable
            ? memoryText(usedGB: m.memoryUsedGB, totalGB: m.memoryTotalGB,
                         detail: false) : "N/A")
        memValueLabel.setColor(!m.memoryAvailable || pressure == "Unknown"
            ? Theme.secondaryText
            : pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : .labelColor)
        memChart.update(values: m.memPoints)
        memorySection.setAccessibilityValueIfChanged(
            m.memoryAvailable
                ? "Memory used \(memValueLabel.stringValue), memory pressure \(pressure)"
                : "Memory status unavailable")

        // Network: one visible line.
        var netParts: [String] = []
        if m.ethConnected {
            let spd = m.ethLinkSpeedBps > 0 ? " \(formatLinkSpeed(m.ethLinkSpeedBps))" : ""
            netParts.append("Eth\(spd)")
        }
        if m.wifiConnected {
            netParts.append("Wi-Fi \(m.wifiRSSI) dBm")
        }
        let netConnectionSummary = !m.networkIPLookupAvailable
            ? "Address lookup failed"
            : !m.networkHasIPv4
                ? "No IPv4 address"
            : netParts.isEmpty
                ? (m.wifiPowerOn ? "No Ethernet or Wi-Fi" : "Wi-Fi off, no Ethernet")
                : netParts.joined(separator: ", ")
        netValueLabel.setText(overviewNetworkText(
            countersAvailable: m.networkAvailable,
            rateAvailable: m.networkRateAvailable,
            rateReasonRawValue: m.networkUnavailableReason,
            rateText: "↓ \(formatRate(m.netInBps)) · ↑ \(formatRate(m.netOutBps))",
            addressLookupAvailable: m.networkIPLookupAvailable,
            hasIPv4: m.networkHasIPv4,
            hasConnection: !netParts.isEmpty,
            wifiPowerOn: m.wifiPowerOn))
        netValueLabel.setColor(m.networkAvailable && m.networkRateAvailable
                               && m.networkIPLookupAvailable && m.networkHasIPv4
                               && !netParts.isEmpty
                               ? .labelColor : Theme.secondaryText)
        networkSection.setAccessibilityValueIfChanged(
            !m.networkAvailable
                ? "Network counters unavailable, \(networkUnavailableLabel(m.networkUnavailableReason)), \(netConnectionSummary)"
                : m.networkRateAvailable
                    ? "Download \(formatRate(m.netInBps)), upload \(formatRate(m.netOutBps)), \(netConnectionSummary)"
                    : "Network rate unavailable, \(networkUnavailableLabel(m.networkUnavailableReason)), \(netConnectionSummary)")

        // Storage
        diskValueLabel.setText(m.diskAvailable ? format("%.0f GB available", m.diskFreeGB) : "N/A")
        diskBar.update(progress: m.diskPercent / 100.0, available: m.diskAvailable)
        diskBar.fillColor = m.diskAvailable ? Theme.diskUsageColor(percent: m.diskPercent) : Theme.secondaryText
        storageSection.setAccessibilityValueIfChanged(
            m.diskAvailable
                ? format("%.0f GB available, %.0f%% used", m.diskFreeGB, m.diskPercent)
                : "Storage volume unavailable")

        // Thermal state and power
        let power = m.powerPresentation
        let thermalState = ProcessInfo.processInfo.thermalState
        let thermal = Theme.thermalStatus(thermalState)
        powerIcon.setTint(thermal.color)
        powerValueLabel.setText(overviewThermalPowerText(
            thermalLabel: thermal.label,
            powerAvailable: power.available,
            powerLabel: power.label,
            wattsText: wattsText(power.watts)))
        powerValueLabel.setColor(thermalState.rawValue != 0 ? thermal.color : .labelColor)
        powerSection.setAccessibilityValueIfChanged(
            "Thermal state \(thermal.label), "
                + (power.available
                    ? "\(power.label) \(wattsText(power.watts))"
                    : "Power unavailable"))
    }
}
