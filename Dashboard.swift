import AppKit

// MARK: - Super-compact overview + 4 clickable detail pages

final class DashboardViewController: NSViewController {
    var onOpenActivityMonitor: (() -> Void)?
    /// Opens the same options menu as right-clicking the status
    /// item, anchored to the header gear button.
    var onOpenOptionsMenu: ((NSView) -> Void)?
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
    private var optionsButton: HoverButton!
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

    // Compact overview rows
    private var cpuValueLabel: NSTextField!
    private var cpuChart: SparklineView!

    private var gpuValueLabel: NSTextField!
    private var gpuChart: SparklineView!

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
        backButton.toolTip = "Back to overview (⌘[)"

        detailTitleLabel = makeLabel("System", font: .systemFont(ofSize: 14, weight: .semibold))
        detailHeaderLeft = makeStack([backButton, detailTitleLabel],
                                     orientation: .horizontal, alignment: .centerY, spacing: 8)
        detailHeaderLeft.isHidden = true

        // Visible options affordance: the same menu as the status
        // item's right-click, discoverable without knowing the
        // gesture. Same HoverButton pill family as Back/footer;
        // compact padding keeps the header height (and therefore
        // the popover height) on its existing rhythm.
        optionsButton = HoverButton(
            title: "",
            image: Symbol.image(name: "gearshape", size: 12.5, weight: .medium) ?? NSImage(),
            target: self,
            action: #selector(optionsClicked))
        optionsButton.isBordered = false
        optionsButton.imagePosition = .imageOnly
        optionsButton.horizontalPadding = 6
        optionsButton.verticalPadding = 2
        optionsButton.contentTintColor = .labelColor
        optionsButton.toolTip = "MiniMonitor options"
        optionsButton.setAccessibilityLabel("MiniMonitor options")
        optionsButton.setAccessibilityHelp(
            "Opens the options menu: detailed menu bar, launch at login, version, and quit")

        let headerRow = makeRow([overviewHeaderLeft, detailHeaderLeft, NSView(), optionsButton],
                                width: innerWidth)

        // 1: Single clickable System section (CPU + GPU + Memory) -> System detail
        // Matches storageSection's 6 pt gap + 8 pt chevron so right edges align vertically.
        let systemContentWidth = innerWidth - 14
        let cpuLine = compactSparklineLine(icon: "cpu", color: Theme.cpu, title: "CPU",
                                           value: "N/A", width: systemContentWidth,
                                           valueLabel: &cpuValueLabel, chart: &cpuChart)
        let gpuLine = compactSparklineLine(icon: "cube", color: Theme.gpu, title: "GPU",
                                           value: "N/A", width: systemContentWidth,
                                           valueLabel: &gpuValueLabel, chart: &gpuChart)
        let memLine = compactSparklineLine(icon: "memorychip", color: Theme.memory, title: "Memory",
                                           value: "N/A", width: systemContentWidth,
                                           valueLabel: &memValueLabel, chart: &memChart)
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
        systemSection.restingAlpha = Theme.pillRestingAlpha
        systemSection.hoverAlpha = 0.11
        systemSection.setAccessibilityLabel("System details")
        systemSection.setAccessibilityHelp("Opens CPU, GPU, and memory details")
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
        powerValueLabel = makeLabel("-- W", font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
        let powerLeft = makeStack([powerIcon, powerTitle, powerValueLabel],
                                  orientation: .horizontal, alignment: .centerY, spacing: 6)
        powerSection = ClickableSectionView(content: makeRow([powerLeft, NSView(), makeChevron()], width: innerWidth)) { [weak self] in
            self?.showPage(.power)
        }
        powerSection.setAccessibilityLabel("Power details")
        powerSection.setAccessibilityHelp("Opens power, temperatures, fan, and thermal details")
        powerSection.setAccessibilityValueIfChanged("Power status unavailable")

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
        activityButton.toolTip = "Open Activity Monitor"

        let quitButton = HoverButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quitButton.isBordered = false
        quitButton.font = .systemFont(ofSize: 11.5)
        quitButton.horizontalPadding = 8
        quitButton.verticalPadding = 4
        quitButton.contentTintColor = .labelColor
        quitButton.toolTip = "Quit MiniMonitor"

        let footerRow = makeRow([activityButton, NSView(), quitButton], width: innerWidth)
        let footerDivider = makeDivider()

        overviewBody = makeStack(
            [systemSection,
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
                ? systemSection : backButton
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

    @objc private func backClicked() {
        showPage(.overview)
    }

    @objc private func optionsClicked() {
        onOpenOptionsMenu?(optionsButton)
    }

    @objc private func activityMonitorClicked() {
        onOpenActivityMonitor?()
    }

    func showPage(_ page: DetailPage) {
        guard page != currentPage else { return }
        let previousPage = currentPage
        let isOverview = (page == .overview)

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
                    || focusedView.isDescendant(of: overviewBody)
        } else {
            focusWillHide = false
        }

        currentPage = page
        overviewHeaderLeft.isHidden = !isOverview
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
                case .overview: target = systemSection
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

        // CPU (temperature = hotter P/E cluster hotspot, smoothed)
        let cpuText: String
        if !m.cpuAvailable {
            cpuText = "N/A"
        } else if let temp = m.cpuHotspotTempC {
            cpuText = "\(percentText(m.cpuUsage, detail: false)) · \(format("%.0f °C", temp))"
        } else {
            cpuText = percentText(m.cpuUsage, detail: false)
        }
        cpuValueLabel.setText(cpuText)
        cpuChart.update(values: m.cpuPoints)

        // GPU
        let gpuText: String
        if m.gpuAvailable {
            gpuText = m.gpuHotspot.available
                ? "\(percentText(m.gpuUsage, detail: false)) · \(format("%.0f °C", m.gpuHotspot.celsius))"
                : percentText(m.gpuUsage, detail: false)
            gpuValueLabel.setText(gpuText)
            gpuValueLabel.setColor(.labelColor)
            if gpuChart.isHidden { gpuChart.isHidden = false }
            gpuChart.update(values: m.gpuPoints)
        } else {
            gpuText = "N/A"
            gpuValueLabel.setText(gpuText)
            gpuValueLabel.setColor(Theme.secondaryText)
            if !gpuChart.isHidden { gpuChart.isHidden = true }
        }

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
        systemSection.setAccessibilityValueIfChanged(
            "CPU \(m.cpuAvailable ? cpuText : "counters unavailable"), "
                + "GPU \(m.gpuAvailable ? gpuText : "utilization unavailable"), "
                + "Memory \(m.memoryAvailable ? memValueLabel.stringValue : "unavailable")"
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
            wattsText: wattsText(power.watts),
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
                ? "\(power.label) \(wattsText(power.watts))"
                : "Power unavailable, SMC System and SoC package readings unavailable")
                + ", \(fanText), thermal pressure \(thermal.label)")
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
    private var lastAccessibilityValue: String?
    private var lastAccessibilityHelp: String?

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

    /// The popover is not necessarily the key window on the first
    /// click after it opens: the app may still be inactive, and
    /// AppKit's default is to spend that click activating the
    /// window without delivering mouseDown. Overview rows are
    /// plain NSViews, so without this the first click on a row
    /// did nothing and only the second navigated. Accept the
    /// activating click as the navigation click it visibly is;
    /// navigation is reversible with Back.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isPressEnabled
    }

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

    /// Accept the activating click, like PressableView: Khan's
    /// first gear click after opening the popover never opened
    /// the menu (the popover stayed open, the second click
    /// worked), and deferring the menu to the next runloop turn
    /// did not help because the action itself never fired. Make
    /// click-through explicit for this borderless custom button
    /// instead of relying on NSButton's default. This applies to
    /// Back, gear, Activity Monitor, Quit, and Speed test alike:
    /// each is a visible pill the user aimed at, and standard
    /// buttons already accept the activating click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isEnabled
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
