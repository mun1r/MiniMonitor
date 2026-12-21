import AppKit

// MARK: - Super-compact overview + 4 clickable detail pages

final class DashboardViewController: NSViewController {
    var onOpenActivityMonitor: (() -> Void)?
    var onProcessesToggled: ((Bool) -> Void)?
    var onPageChanged: ((DetailPage) -> Void)?
    var onLayoutChanged: (() -> Void)?

    private(set) var processesVisible = false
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
    private var listButton: HoverButton!
    private var systemSection: ClickableSectionView!
    private var networkSection: ClickableSectionView!
    private var storageSection: ClickableSectionView!
    private var powerSection: ClickableSectionView!
    private var overviewBody: NSStackView!
    private var detailContainer: NSStackView!
    private var lastSnapshot: MMMonitorSnapshot?

    private var systemDetailView: SystemDetailView?
    private var networkDetailView: NetworkDetailView?
    private var diskDetailView: DiskDetailView?
    private var powerDetailView: PowerDetailView?

    // Compact overview rows. CPU/GPU/Memory values are split into a
    // fixed-width left-aligned primary label (percent / used GB),
    // anchored at the same x as the Network/Storage/Power values
    // below, and a secondary label (separator + temperature /
    // slash + total) starting at a fixed x, so separators share
    // one column regardless of digit count without the values
    // floating away from their titles.
    private var cpuPrimaryLabel: NSTextField!
    private var cpuSecondaryLabel: NSTextField!
    private var cpuChart: SparklineView!

    private var gpuPrimaryLabel: NSTextField!
    private var gpuSecondaryLabel: NSTextField!
    private var gpuChart: SparklineView!

    private var memPrimaryLabel: NSTextField!
    private var memSecondaryLabel: NSTextField!
    private var memChart: SparklineView!

    private var netValueLabel: NSTextField!

    private var diskValueLabel: NSTextField!
    private var diskBar: PillBarView!

    private var powerIcon: NSImageView!
    private var powerValueLabel: NSTextField!

    private var processDrawer: NSStackView!
    private var processStatusLabel: NSTextField!
    private var cpuRows: [ProcessRow] = []
    private var ramRows: [ProcessRow] = []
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
        // Measure the visible body stack directly: the scroll view's
        // document view can retain the previous page's frame height,
        // which left the short Network page in a tall popover.
        let visibleBody = currentPage == .overview
            ? overviewBody : detailContainer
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
        if !enabled {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    // MARK: Layout

    override func loadView() {
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: innerWidth + 32, height: 280))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .followsWindowActiveState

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
        backButton.horizontalPadding = 7
        backButton.verticalPadding = 3
        backButton.contentTintColor = .labelColor
        backButton.toolTip = "Back to overview (⌘[)"

        detailTitleLabel = makeLabel("System", font: .systemFont(ofSize: 14, weight: .semibold))
        detailHeaderLeft = makeStack([backButton, detailTitleLabel],
                                     orientation: .horizontal, alignment: .centerY, spacing: 8)
        detailHeaderLeft.isHidden = true

        listButton = HoverButton(
            title: "Processes",
            image: Symbol.image(name: "list.bullet.rectangle", size: 11.5, weight: .medium) ?? NSImage(),
            target: self,
            action: #selector(toggleProcessesClicked))
        listButton.isBordered = false
        listButton.imagePosition = .imageLeading
        listButton.font = .systemFont(ofSize: 11, weight: .medium)
        listButton.horizontalPadding = 7
        listButton.verticalPadding = 3
        listButton.contentTintColor = .labelColor
        listButton.toolTip = "Show/hide top CPU and memory processes"
        listButton.setAccessibilityLabel("Top processes")
        listButton.setAccessibilityHelp("Shows or hides the top CPU and memory processes")
        updateProcessesToggleAccessibility()

        let headerRow = makeRow([overviewHeaderLeft, detailHeaderLeft, NSView(), listButton], width: innerWidth)

        // 1: Single clickable System section (CPU + GPU + Memory) -> System detail
        // Matches storageSection's 6 pt gap + 8 pt chevron so right edges align vertically.
        let systemContentWidth = innerWidth - 14
        let cpuLine = compactSparklineLine(icon: "cpu", color: Theme.cpu, title: "CPU",
                                           width: systemContentWidth,
                                           primaryLabel: &cpuPrimaryLabel,
                                           secondaryLabel: &cpuSecondaryLabel,
                                           chart: &cpuChart)
        let gpuLine = compactSparklineLine(icon: "cube", color: Theme.gpu, title: "GPU",
                                           width: systemContentWidth,
                                           primaryLabel: &gpuPrimaryLabel,
                                           secondaryLabel: &gpuSecondaryLabel,
                                           chart: &gpuChart)
        let memLine = compactSparklineLine(icon: "memorychip", color: Theme.memory, title: "Memory",
                                           width: systemContentWidth,
                                           primaryLabel: &memPrimaryLabel,
                                           secondaryLabel: &memSecondaryLabel,
                                           chart: &memChart)
        let systemLines = makeStack([cpuLine, gpuLine, memLine],
                                    orientation: .vertical, alignment: .leading, spacing: 5)
        systemSection = ClickableSectionView(
            content: makeRow([systemLines, makeChevron()], width: innerWidth, spacing: 6)
        ) { [weak self] in
            self?.showPage(.system)
        }
        // Subtle resting background groups CPU/GPU/Memory as one
        // clickable section (one chevron, not three).
        systemSection.showsRestingBackground = true
        systemSection.setAccessibilityLabel("System details")
        systemSection.setAccessibilityHelp("Opens CPU, GPU, memory, and temperature details")
        systemSection.setAccessibilityValue("CPU, GPU, and memory status unavailable")

        // 2: One-line Network row (live rates; Eth/Wi-Fi summary is on
        // the detail page and in this row's accessibility value, while
        // abnormal reasons stay visible in the value itself).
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

        // 3: Compact Storage row (free GB + inline pill bar) -> Disk detail
        let diskIcon = Symbol.iconView(name: "internaldrive", color: Theme.storage, size: 13)
        let diskTitle = makeLabel("Storage", font: .systemFont(ofSize: 12.5, weight: .medium))
        diskTitle.translatesAutoresizingMaskIntoConstraints = false
        diskTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        diskValueLabel = makeLabel("Disk N/A", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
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
        storageSection.setAccessibilityHelp("Opens disk usage, I/O, and internal SSD SMART details")
        storageSection.setAccessibilityValueIfChanged("Storage status unavailable")

        // 4: One-line Power row -> Power detail. Same fixed 56 pt
        // title column as CPU/GPU/Memory/Network/Storage, so the
        // value column starts at the same x; fan RPM and thermal
        // Normal live on the detail page/accessibility value, while
        // non-nominal thermal stays in the value text.
        powerIcon = Symbol.iconView(name: "bolt.fill", color: Theme.secondaryText, size: 13)
        let powerTitle = makeLabel("Power", font: .systemFont(ofSize: 12.5, weight: .medium))
        powerTitle.translatesAutoresizingMaskIntoConstraints = false
        powerTitle.widthAnchor.constraint(equalToConstant: 56).isActive = true
        powerValueLabel = makeLabel("--W", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        let powerLeft = makeStack([powerIcon, powerTitle, powerValueLabel],
                                  orientation: .horizontal, alignment: .centerY, spacing: 6)
        powerSection = ClickableSectionView(content: makeRow([powerLeft, NSView(), makeChevron()], width: innerWidth)) { [weak self] in
            self?.showPage(.power)
        }
        powerSection.setAccessibilityLabel("Power details")
        powerSection.setAccessibilityHelp("Opens power, fan, and thermal details")
        powerSection.setAccessibilityValueIfChanged("Power status unavailable")

        // Top processes drawer (hidden by default: zero process syscalls)
        let cpuColumn = processColumn(title: "TOP CPU", context: "Top CPU process", rows: &cpuRows)
        let ramColumn = processColumn(title: "TOP MEMORY", context: "Top memory process", rows: &ramRows)
        let processColumns = makeStack([cpuColumn, ramColumn],
                                       orientation: .horizontal, alignment: .top, spacing: 12)
        processColumns.distribution = .fillEqually
        processColumns.translatesAutoresizingMaskIntoConstraints = false
        processColumns.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        processStatusLabel = makeLabel(
            "Your processes · collecting…",
            font: .systemFont(ofSize: 10, weight: .medium),
            color: Theme.secondaryText)
        processStatusLabel.setAccessibilityLabel("Top processes status")
        processDrawer = makeStack(
            [makeDivider(), processStatusLabel, processColumns],
            orientation: .vertical, alignment: .leading, spacing: 5)
        processDrawer.isHidden = true

        // Footer
        let activityButton = HoverButton(
            title: "Activity Monitor",
            image: Symbol.image(name: "arrow.up.right.square", size: 12, weight: .regular) ?? NSImage(),
            target: self,
            action: #selector(activityMonitorClicked))
        activityButton.isBordered = false
        activityButton.imagePosition = .imageLeading
        activityButton.font = .systemFont(ofSize: 11.5)
        activityButton.contentTintColor = Theme.secondaryText
        activityButton.toolTip = "Open Activity Monitor"

        let quitButton = HoverButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quitButton.isBordered = false
        quitButton.font = .systemFont(ofSize: 11.5)
        quitButton.contentTintColor = Theme.secondaryText
        quitButton.toolTip = "Quit MiniMonitor"

        let footerRow = makeRow([activityButton, NSView(), quitButton], width: innerWidth)
        let footerDivider = makeDivider()

        overviewBody = makeStack(
            [systemSection,
             makeDivider(), networkSection,
             makeDivider(), storageSection,
             makeDivider(), powerSection,
             processDrawer],
            orientation: .vertical, alignment: .leading, spacing: 4)
        overviewBody.translatesAutoresizingMaskIntoConstraints = false

        detailContainer = makeStack([], orientation: .vertical, alignment: .leading, spacing: 0)
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.isHidden = true

        // Sticky chrome: header (Back/title/Processes) and footer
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

    private func makeChevron() -> NSTextField {
        let chevron = makeLabel("›", font: .systemFont(ofSize: 13, weight: .semibold), color: Theme.secondaryText)
        chevron.alignment = .right
        chevron.constrain(width: 8)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        return chevron
    }

    private func compactSparklineLine(icon: String,
                                      color: NSColor,
                                      title: String,
                                      width: CGFloat,
                                      primaryLabel: inout NSTextField!,
                                      secondaryLabel: inout NSTextField!,
                                      chart: inout SparklineView!) -> NSView {
        let iconView = Symbol.iconView(name: icon, color: color, size: 13)
        let titleLabel = makeLabel(title, font: .systemFont(ofSize: 12.5, weight: .medium))
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.widthAnchor.constraint(equalToConstant: 56).isActive = true

        // Fixed primary column, left-aligned at the same x as the
        // Network/Storage/Power values (same icon + 56 pt title +
        // 6 pt spacing), so the value stays anchored to its title
        // instead of floating right. 36 pt at 12.5 pt semibold
        // monospaced digits is sized for the longest primaries
        // ("100%", "16.0", "N/A" — roughly 34 pt of glyphs) with
        // only ~2 pt slack; a wider column left a visible void
        // after the title. The secondary label ("· 51°C",
        // "/ 16 GB") then always starts at the same x; its own
        // tail may grow (e.g. 125°C) into the spacer before the
        // sparkline without shifting anything else. No padding
        // spaces: alignment is frame geometry, and accessibility
        // text is built separately in PureLogic.
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        let primaryField = makeLabel("N/A", font: valueFont)
        primaryField.alignment = .left
        primaryField.translatesAutoresizingMaskIntoConstraints = false
        primaryField.widthAnchor.constraint(equalToConstant: 36).isActive = true
        primaryField.setContentHuggingPriority(.required, for: .horizontal)
        primaryField.setContentCompressionResistancePriority(.required, for: .horizontal)
        let secondaryField = makeLabel("", font: valueFont)
        let valueStack = makeStack([primaryField, secondaryField],
                                   orientation: .horizontal, alignment: .centerY, spacing: 3)
        let left = makeStack([iconView, titleLabel, valueStack],
                             orientation: .horizontal, alignment: .centerY, spacing: 6)

        let sparkline = SparklineView()
        sparkline.lineColor = color
        sparkline.showSpanBadge = false
        sparkline.setAccessibilityLabel("\(title) history")
        sparkline.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sparkline.widthAnchor.constraint(equalToConstant: 64),
            sparkline.heightAnchor.constraint(equalToConstant: 18),
        ])

        primaryLabel = primaryField
        secondaryLabel = secondaryField
        chart = sparkline

        return makeRow([left, NSView(), sparkline], width: width)
    }

    private func processColumn(title: String, context: String, rows: inout [ProcessRow]) -> NSStackView {
        let header = makeLabel(title, font: .systemFont(ofSize: 10, weight: .bold),
                               color: Theme.secondaryText)
        let column = makeStack([header], orientation: .vertical, alignment: .leading, spacing: 2.5)
        column.translatesAutoresizingMaskIntoConstraints = false

        rows = (0..<5).map { _ in
            let row = ProcessRow(context: context)
            row.view.onPress = { [weak self] in self?.activityMonitorClicked() }
            return row
        }
        for row in rows {
            column.addArrangedSubview(row.view)
            row.view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return column
    }

    // MARK: Actions & Navigation

    override func viewDidAppear() {
        super.viewDidAppear()
        // Opening the popover with the mouse must not leave a blue focus
        // box on AppKit's initial first responder. Start with no control
        // focused and non-keyboard modality; the first Tab then enters
        // the key-view loop at Processes and makes the ring visible.
        KeyboardFocusVisibility.isKeyboard = false
        installFocusModalityMonitor()
        installAccessibilityObserver()
        refreshAccessibilityDisplay()
        if let window = view.window {
            window.autorecalculatesKeyViewLoop = true
            // A restored detail page starts Tab at Back, not at the
            // hidden Processes toggle.
            window.initialFirstResponder = currentPage == .overview
                ? listButton : backButton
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
    /// Back -> section, vanished process row -> Processes) keeps the
    /// ring, while the same transfer after a mouse click does not
    /// suddenly draw one. VoiceOver press sets non-keyboard modality
    /// in `PressableView.accessibilityPerformPress()`.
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
                self.showPage(.overview)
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

    private func updateProcessesToggleAccessibility() {
        listButton.setAccessibilityExpanded(processesVisible)
        listButton.setAccessibilityValue(processesVisible ? "expanded" : "collapsed")
    }

    /// Single state transition for the drawer so the visible drawer,
    /// toggle affordance/accessibility state, and sampler flag cannot
    /// drift apart. Entering a detail page closes the drawer; returning
    /// to overview does not reopen it unexpectedly.
    private func setProcessesVisible(_ visible: Bool) {
        guard processesVisible != visible else {
            updateProcessesToggleAccessibility()
            return
        }
        processesVisible = visible
        processDrawer.isHidden = !visible
        listButton.isActive = visible
        listButton.contentTintColor = visible ? Theme.cpu : .labelColor
        updateProcessesToggleAccessibility()
        onProcessesToggled?(visible)
    }

    @objc private func toggleProcessesClicked() {
        setProcessesVisible(!processesVisible)
        onLayoutChanged?()
        view.window?.recalculateKeyViewLoop()
    }

    @objc private func backClicked() {
        showPage(.overview)
    }

    @objc private func activityMonitorClicked() {
        onOpenActivityMonitor?()
    }

    func showPage(_ page: DetailPage) {
        guard page != currentPage else { return }
        let previousPage = currentPage
        let isOverview = (page == .overview)

        // Stop invisible process sampling before the detail page becomes
        // visible. This also closes the drawer, so overview never comes
        // back with a stale expanded state.
        if !isOverview {
            setProcessesVisible(false)
        }

        // If keyboard focus is inside the side being hidden, move it to
        // the corresponding visible navigation control rather than
        // leaving first responder on a hidden view.
        let focusedView = view.window?.firstResponder as? NSView
        let focusWillHide: Bool
        if let focusedView {
            focusWillHide = isOverview
                ? focusedView.isDescendant(of: detailHeaderLeft)
                    || focusedView.isDescendant(of: detailContainer)
                : focusedView.isDescendant(of: overviewHeaderLeft)
                    || focusedView === listButton
                    || focusedView.isDescendant(of: overviewBody)
        } else {
            focusWillHide = false
        }

        currentPage = page
        overviewHeaderLeft.isHidden = !isOverview
        listButton.isHidden = !isOverview
        detailHeaderLeft.isHidden = isOverview
        detailTitleLabel.setText(page.title)

        overviewBody.isHidden = !isOverview
        detailContainer.isHidden = isOverview

        if !isOverview {
            for sub in detailContainer.arrangedSubviews {
                detailContainer.removeArrangedSubview(sub)
                sub.removeFromSuperview()
            }
            let detailView: NSView
            switch page {
            case .system:
                let v = systemDetailView ?? SystemDetailView(width: innerWidth)
                systemDetailView = v
                detailView = v
            case .network:
                let v = networkDetailView ?? NetworkDetailView(width: innerWidth)
                v.onLayoutChanged = { [weak self] in self?.onLayoutChanged?() }
                networkDetailView = v
                detailView = v
            case .disk:
                let v = diskDetailView ?? DiskDetailView(width: innerWidth)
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
                case .system: target = systemSection
                case .network: target = networkSection
                case .disk: target = storageSection
                case .power: target = powerSection
                case .overview: target = listButton
                }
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
        case .system:
            systemDetailView?.update(with: m)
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

        // CPU (temperature = hotter P/E cluster hotspot, smoothed).
        // Primary/secondary parts come from PureLogic so the fixed
        // primary column and the natural accessibility text are
        // unit-tested; the labels only render them.
        let cpuValue = overviewPercentValue(
            available: m.cpuAvailable, percent: m.cpuUsage,
            tempC: m.cpuHotspotTempC)
        cpuPrimaryLabel.setText(cpuValue.primary)
        cpuSecondaryLabel.setText(cpuValue.secondary)
        cpuChart.update(values: m.cpuPoints)

        // GPU
        let gpuValue = overviewPercentValue(
            available: m.gpuAvailable, percent: m.gpuUsage,
            tempC: m.gpuHotspot.available ? m.gpuHotspot.celsius : nil)
        gpuPrimaryLabel.setText(gpuValue.primary)
        gpuSecondaryLabel.setText(gpuValue.secondary)
        let gpuColor: NSColor = m.gpuAvailable ? .labelColor
                                               : Theme.secondaryText
        gpuPrimaryLabel.setColor(gpuColor)
        gpuSecondaryLabel.setColor(gpuColor)
        if m.gpuAvailable {
            if gpuChart.isHidden { gpuChart.isHidden = false }
            gpuChart.update(values: m.gpuPoints)
        } else if !gpuChart.isHidden {
            gpuChart.isHidden = true
        }

        // Memory
        let pressure = m.memoryPressureText
        let memValue = overviewMemoryValue(
            available: m.memoryAvailable, usedGB: m.memoryUsedGB,
            totalGB: m.memoryTotalGB)
        memPrimaryLabel.setText(memValue.primary)
        memSecondaryLabel.setText(memValue.secondary)
        let memColor: NSColor = !m.memoryAvailable || pressure == "Unknown"
            ? Theme.secondaryText
            : pressure == "Critical" ? Theme.hot
            : pressure == "Warning" ? Theme.warn : .labelColor
        memPrimaryLabel.setColor(memColor)
        memSecondaryLabel.setColor(memColor)
        memChart.update(values: m.memPoints)
        systemSection.setAccessibilityValueIfChanged(
            "CPU \(m.cpuAvailable ? cpuValue.accessibility : "counters unavailable"), "
                + "GPU \(m.gpuAvailable ? gpuValue.accessibility : "utilization unavailable"), "
                + "Memory \(m.memoryAvailable ? memValue.accessibility : "unavailable")"
                + (m.memoryAvailable ? ", pressure \(pressure)" : ""))

        // Network: one visible line. The Eth/Wi-Fi summary removed
        // from the row remains in the accessibility value (and on the
        // detail page); abnormal reasons stay visible via the pure
        // overview text decision.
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
        diskValueLabel.setText(m.diskAvailable ? format("%.0f GB free", m.diskFreeGB) : "Disk N/A")
        diskBar.update(progress: m.diskPercent / 100.0, available: m.diskAvailable)
        diskBar.fillColor = m.diskAvailable ? Theme.diskUsageColor(percent: m.diskPercent) : Theme.secondaryText
        storageSection.setAccessibilityValueIfChanged(
            m.diskAvailable
                ? format("%.0f GB free, %.0f%% used", m.diskFreeGB, m.diskPercent)
                : "Storage volume unavailable")

        // Power & Thermal: shared presentation (SMC whole-system
        // preferred, SoC package fallback). Color follows Apple's
        // thermal state only; wattage never implies severity.
        let power = m.powerPresentation
        let thermalState = ProcessInfo.processInfo.thermalState
        powerIcon.setTint(Theme.powerColor(available: power.available,
                                           thermalState: thermalState))
        let thermal = Theme.thermalStatus(thermalState)
        powerValueLabel.setText(overviewPowerText(
            available: power.available,
            sourceLabel: power.label,
            wattsText: format("%.1fW", power.watts),
            thermalRawValue: thermalState.rawValue,
            thermalLabel: thermal.label))
        // Non-nominal thermal colors the whole value (the label is
        // appended there); nominal available watts stay primary and
        // unavailable watts stay secondary.
        powerValueLabel.setColor(thermalState.rawValue != 0
                                 ? thermal.color
                                 : power.available ? .labelColor
                                                   : Theme.secondaryText)
        // Fan RPM and thermal Normal are no longer visible text, but
        // VoiceOver keeps both; fan absence is stated, not omitted.
        let fanText = m.hasFan ? format("fan %.0f RPM", m.fanRPM)
                               : "fan unavailable"
        powerSection.setAccessibilityValueIfChanged(
            (power.available
                ? format("%@ %.1f W", power.label, power.watts)
                : "Power unavailable, SMC System and SoC package readings unavailable")
                + ", \(fanText), thermal pressure \(thermal.label)")

        // Top processes drawer: scope is honest (real UID unless
        // root), CPU ranking waits for a valid delta, and an empty
        // drawer always explains itself visually and to VoiceOver.
        if processesVisible {
            let scope = m.processesScopeAllUsers
                ? "All processes" : "Your processes"
            let status: String
            if !m.processesAvailable {
                status = "\(scope) · sampling unavailable"
            } else if !m.processCPURankingAvailable {
                status = "\(scope) · CPU ranking collecting…"
            } else if m.topCPUProcesses.isEmpty && m.topRAMProcesses.isEmpty {
                status = "\(scope) · no processes found"
            } else {
                status = scope
            }
            processStatusLabel.setText(status)
            processStatusLabel.setAccessibilityValue(status)
            updateRows(cpuRows, with: m.processesAvailable && m.processCPURankingAvailable ? m.topCPUProcesses : []) { item in
                (format("%.1f%%", item.cpuPercent),
                 item.cpuPercent >= 50 ? Theme.hot : Theme.cpu)
            }
            updateRows(ramRows, with: m.processesAvailable ? m.topRAMProcesses : []) { item in
                (formatProcessMemory(item.memoryMB),
                 item.memoryMB >= 2048 ? Theme.hot : Theme.memory)
            }
        }
    }

    private func updateRows(_ rows: [ProcessRow],
                            with items: [MMProcessItem],
                            value: (MMProcessItem) -> (String, NSColor)) {
        for (index, row) in rows.enumerated() {
            guard index < items.count else {
                if !row.view.isHidden {
                    let wasFocused = view.window?.firstResponder === row.view
                    row.view.isHidden = true
                    if wasFocused {
                        let generation = focusTransferGeneration
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.currentPage == .overview,
                                  self.processesVisible,
                                  self.focusTransferGeneration == generation
                            else { return }
                            self.view.window?.makeFirstResponder(self.listButton)
                        }
                    }
                }
                continue
            }
            let item = items[index]
            if row.view.isHidden { row.view.isHidden = false }
            row.nameLabel.setText(item.processName)
            let (text, color) = value(item)
            row.valueLabel.setText(text)
            row.valueLabel.setColor(color)
            row.view.dynamicToolTip = "\(item.processName) (PID \(item.pid)) · Click for Activity Monitor"
            row.view.setAccessibilityLabel("\(row.context): \(item.processName)")
            row.view.setAccessibilityValueIfChanged(text)
            row.view.setAccessibilityHelp("Opens Activity Monitor")
        }
    }
}

// MARK: - Interactive controls

/// Shared input-modality state for focus-visible rings in the popover.
private enum KeyboardFocusVisibility {
    static var isKeyboard = false
}

/// Shared activation behavior for the custom overview rows. Mouse click,
/// VoiceOver press, and Full Keyboard Access (Tab focus + Space/Return)
/// all funnel through `activate()` exactly once per activation. The row
/// is one accessibility button; its visual children are not separate
/// VoiceOver stops because the label/value summarize the row.
private class PressableView: NSView {
    var onPress: (() -> Void)?
    var hoverCornerRadius: CGFloat = 6
    var hoverAlpha: CGFloat = 0.06
    var showsRestingBackground = false {
        didSet { updateHoverBackground() }
    }

    private var hoverArea: NSTrackingArea?
    private var isHovering = false
    private var lastAccessibilityValue: String?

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
        !isHiddenOrHasHiddenAncestor
    }

    func setAccessibilityValueIfChanged(_ value: String) {
        guard value != lastAccessibilityValue else { return }
        lastAccessibilityValue = value
        setAccessibilityValue(value)
    }

    @discardableResult
    func activate() -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let onPress else { return false }
        if isHovering {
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
        super.mouseDown(with: event)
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
        guard KeyboardFocusVisibility.isKeyboard,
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

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHoverBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHoverBackground()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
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
        if isHovering { updateHoverBackground() }
    }

    private func updateHoverBackground() {
        wantsLayer = true
        layer?.cornerRadius = hoverCornerRadius
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let alpha = Theme.increaseContrast
                ? min(hoverAlpha * 2.2, 0.22) : hoverAlpha
            let restingAlpha = Theme.contrastAlpha(normal: 0.035,
                                                   increased: 0.09)
            layer?.backgroundColor = isHovering
                ? NSColor.labelColor.withAlphaComponent(alpha).cgColor
                : showsRestingBackground
                    ? NSColor.labelColor.withAlphaComponent(restingAlpha).cgColor
                    : NSColor.clear.cgColor
        }
    }
}

/// Clickable wrapper for summary rows: subtle hover highlight and
/// pointing-hand cursor so each row reads as navigable to its detail page.
private final class ClickableSectionView: PressableView {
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
final class HoverButton: NSButton {
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 3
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
        layer?.cornerRadius = 6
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
        layer?.cornerRadius = 6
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
                        ? Theme.contrastAlpha(normal: 0.14, increased: 0.24)
                        : Theme.contrastAlpha(normal: 0.06, increased: 0.13))
            }
            layer?.backgroundColor = color.cgColor
        }
    }
}

/// Row view with hover highlight, pointing-hand cursor, and dynamic tooltip
/// so the click target is discoverable and 2s refreshes never cancel tooltips.
private final class ProcessRowView: PressableView, NSViewToolTipOwner {
    var dynamicToolTip: String = ""
    private var tipTag: NSView.ToolTipTag?
    private var lastTipBounds: NSRect = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hoverCornerRadius = 4
        hoverAlpha = 0.08
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        if bounds != lastTipBounds {
            if let tipTag { removeToolTip(tipTag) }
            lastTipBounds = bounds
            tipTag = bounds.isEmpty ? nil : addToolTip(bounds, owner: self, userData: nil)
        }
    }

    func view(_ view: NSView,
              stringForToolTip tag: NSView.ToolTipTag,
              point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        dynamicToolTip
    }
}

private final class ProcessRow {
    let context: String
    let view = ProcessRowView()
    let nameLabel = makeLabel("", font: .systemFont(ofSize: 10.5))
    let valueLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 10, weight: .semibold))
    let chevronLabel = makeLabel("›", font: .systemFont(ofSize: 11, weight: .semibold),
                                 color: .tertiaryLabelColor)

    init(context: String) {
        self.context = context
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setAccessibilityLabel(context)
        view.setAccessibilityValue("Unavailable")
        view.setAccessibilityHelp("Opens Activity Monitor")

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(rawValue: 1), for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        valueLabel.alignment = .right
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        chevronLabel.translatesAutoresizingMaskIntoConstraints = false
        chevronLabel.setContentHuggingPriority(.required, for: .horizontal)

        view.addSubview(nameLabel)
        view.addSubview(valueLabel)
        view.addSubview(chevronLabel)
        NSLayoutConstraint.activate([
            view.heightAnchor.constraint(equalToConstant: 16.5),
            nameLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            nameLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: valueLabel.leadingAnchor, constant: -4),
            valueLabel.trailingAnchor.constraint(equalTo: chevronLabel.leadingAnchor, constant: -1),
            valueLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: 42),
            chevronLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -1),
            chevronLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        view.setAccessibilityChildren([])
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
