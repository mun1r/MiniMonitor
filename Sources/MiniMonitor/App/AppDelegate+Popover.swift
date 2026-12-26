import AppKit
import Darwin

// MARK: - Popover lifecycle, sizing, appearance, and outside-click monitors

extension AppDelegate {
    // MARK: Event monitors (click outside / Esc closes the popover)
    //
    // The popover is .applicationDefined, so dismissal is owned here:
    // the global monitor sees mouse-downs in other apps, the local
    // monitor sees our own events before dispatch. Clicks inside the
    // popover and on the status button are left alone; the status
    // button's action owns toggling and the options menu, acting on
    // press like system menu bar items. Outside clicks are never
    // consumed, so the click still reaches its target.

    private func startEventMonitors() {
        stopEventMonitors()
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, self.popover.isShown else { return }
            // The status item lives in the system menu bar process,
            // so its real mouse-down arrives here too. It is not an
            // outside click: the status-button action owns toggling.
            // Closing here as well made one click toggle twice.
            guard !self.pointerInStatusButton() else { return }
            // AppKit may also deliver a copy of an activating click
            // targeting the popover window itself to global monitors.
            // That is not an outside click either.
            if let panelNumber = self.popoverWindow?.windowNumber,
               panelNumber > 0, event.windowNumber == panelNumber {
                return
            }
            self.closePopover()
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                // Esc (53) closes the popover only when targeting the popover window.
                if event.keyCode == 53, self.isEventInsidePopover(event) {
                    self.closePopover()
                    return nil
                }
                return event
            }
            if self.isEventInsidePopover(event)
                || self.isEventOnStatusButton(event) {
                return event
            }
            self.closePopover()
            return event
        }
    }

    func stopEventMonitors() {
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }

    private var popoverWindow: NSWindow? {
        dashboard?.view.window ?? popover.contentViewController?.view.window
    }

    private func isEventInsidePopover(_ event: NSEvent) -> Bool {
        guard let window = popoverWindow else { return false }
        return event.window === window
            || (window.windowNumber > 0 && event.windowNumber == window.windowNumber)
    }

    private func isEventOnStatusButton(_ event: NSEvent) -> Bool {
        guard let button = statusItem.button,
              event.window === button.window else {
            return false
        }
        return button.convert(button.bounds, to: nil)
            .contains(event.locationInWindow)
    }

    /// Real cursor position against the status button's screen frame.
    /// Synthetic click events on macOS 27 carry a fake centre
    /// location, so this is the reliable "clicked the icon" test.
    private func pointerInStatusButton() -> Bool {
        guard let window = statusItem.button?.window else { return false }
        // The whole status-item window, not just the button bounds:
        // MenuBarAgent's hit area is the item, and a click near its
        // edge that missed the narrower button frame was treated as
        // an outside click (close) followed by the toggle (reopen),
        // which flickered.
        return window.frame.contains(NSEvent.mouseLocation)
    }

    /// Keep the popover in the same light/dark family as macOS and the
    /// right-click menu. The vibrant variants preserve NSPopover's native
    /// glass material; assigning nil would reset it to vibrant light even
    /// when the system is dark.
    func applySystemAppearanceToPopover() {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let appearance = NSAppearance(named: isDark ? .vibrantDark : .vibrantLight)
        if popover.appearance?.name != appearance?.name {
            popover.appearance = appearance
        }
    }

    private func fittedPopoverSize(for dashboard: DashboardViewController) -> NSSize {
        let fitting = dashboard.preferredContentSizeForPopover
        let screenHeight = (statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 768
        let maxHeight = floor(min(690, max(360, screenHeight - 36)))
        let needsScroll = fitting.height > maxHeight + 1
        dashboard.setVerticalScrollingEnabled(needsScroll)
        return NSSize(width: fitting.width, height: min(fitting.height, maxHeight))
    }

    /// Refit after a refresh or a structural layout change.
    /// Ordinary refresh ticks (`resetStableHeight == false`) may
    /// only grow the applied height for the current page; a
    /// smaller fitting measurement is held until the page changes
    /// or a structural change (speed-test row) resets it. Width is
    /// constant by construction. This stops the grow/shrink
    /// oscillation that made the popover jitter every refresh.
    func resizePopoverToFit(resetStableHeight: Bool = false) {
        guard let dashboard = dashboard, popover.isShown else { return }
        let fitted = fittedPopoverSize(for: dashboard)
        let reset = resetStableHeight
            || stablePopoverPage != dashboard.currentPage
        stablePopoverHeightValue = CGFloat(stablePopoverHeight(
            current: Double(stablePopoverHeightValue),
            measured: Double(fitted.height),
            reset: reset))
        stablePopoverPage = dashboard.currentPage
        let target = NSSize(width: fitted.width,
                            height: stablePopoverHeightValue)
        if abs(target.width - popover.contentSize.width) > 0.5 ||
            abs(target.height - popover.contentSize.height) > 0.5 {
            popover.contentSize = target
        }
    }

    // MARK: Popover

    @objc func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    private func openPopover() {
        if !popover.isShown {
            showPopover()
        }
    }

    func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }

        includeDiskDetail.value = false
        includeMemoryProcesses.value = false
        setCPUDetailVisible(false)
        popoverSession += 1
        let session = popoverSession

        let viewController = DashboardViewController()
        viewController.onOpenActivityMonitor = { [weak self] in
            self?.openActivityMonitor()
        }
        viewController.onLayoutChanged = { [weak self] in
            // Page changes and speed-test row height changes are
            // structural: allow the held height to reset.
            self?.resizePopoverToFit(resetStableHeight: true)
        }
        viewController.onPageChanged = { [weak self] page in
            guard let self else { return }
            self.includeDiskDetail.value = (page == .disk)
            self.includeMemoryProcesses.value = (page == .memoryProcesses)
            self.setCPUDetailVisible(page == .cpu)
            guard self.isPopoverOpen else { return }
            if page == .disk {
                let flag = self.includeDiskDetail
                let alertsFlag = self.alertsSamplingFlag
                self.sampleAndRefresh(session: self.popoverSession, checkSleeping: true,
                    sample: { monitor -> (MMMonitorSnapshot, (Bool, AlertCapture?))? in
                        guard flag.value else { return nil }
                        let selection = alertsFlag.state
                        let capture = selection.visible ? AlertCapture(
                            revision: selection.revision,
                            sampledAt: ProcessInfo.processInfo.systemUptime,
                            thermalRawValue: -1) : nil
                        var snap = MMMonitorSnapshot()
                        let smartFresh = mm_monitor_sample_disk_detail(monitor, &snap)
                        return (snap, (smartFresh, capture))
                    }, onRefresh: { [weak self] snapshot, observation in
                        // Off-cadence SMART must not advance other debounce counts.
                        guard let self, observation.0, snapshot.hasSmart else { return }
                        self.evaluateFreshSmart(with: snapshot, capture: observation.1)
                    })
            } else if page == .memoryProcesses {
                let flag = self.includeMemoryProcesses
                self.sampleAndRefresh(session: self.popoverSession, checkSleeping: true,
                    sample: { monitor -> (MMMonitorSnapshot, Bool)? in
                        guard flag.value else { return nil }
                        var snap = MMMonitorSnapshot()
                        mm_monitor_sample_memory_processes(monitor, true, &snap)
                        return (snap, false)
                    }, onRefresh: { _, _ in })
            }
        }

        dashboard = viewController
        popover.contentViewController = viewController
        applySystemAppearanceToPopover()

        _ = viewController.view
        if let initial = latestSnapshot {
            // Instant first paint with the continuous 2-minute background history.
            viewController.update(with: initial)
        }
        // Restore a recently closed detail page.
        let restoredPage: DetailPage
        if let lastClosedAt,
           mm_elapsed_within_window(lastClosedAt.timeIntervalSince1970,
                                    Date().timeIntervalSince1970,
                                    Self.pageRestoreWindowSeconds) {
            restoredPage = lastClosedPage
        } else {
            restoredPage = .overview
            lastClosedPage = .overview
            lastClosedAt = nil
        }
        if restoredPage != .overview {
            viewController.showPage(restoredPage)
            if let initial = latestSnapshot {
                viewController.update(with: initial)
            }
        }
        let initialSize = fittedPopoverSize(for: viewController)
        stablePopoverHeightValue = initialSize.height
        stablePopoverPage = viewController.currentPage
        popover.contentSize = initialSize

        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // A restored Disk page samples I/O/SMART now (SMART throttle
        // still applies inside the sampler).
        viewController.requestCurrentPageRefresh()

        // Refresh UI-only sensors (CoreWLAN, IP, Disk) asynchronously without
        // resetting histories or pushing an off-cadence chart point.
        sampleAndRefresh(session: session, checkSleeping: true, sample: { [weak self] monitor in
            let needsNetWarmup = mm_monitor_needs_net_warmup(monitor)
            self?.sampleWiFi()
            var snap = MMMonitorSnapshot()
            _ = mm_monitor_sample_full(monitor, true, false, Int32(ProcessInfo.processInfo.thermalState.rawValue), &snap)
            return (snap, needsNetWarmup)
        }, onRefresh: { [weak self] snapshot, needsNetWarmup in
            guard let self else { return }
            self.updateMenuBar(with: snapshot)
            if needsNetWarmup {
                self.scheduleNetWarmup(session: session)
            }
        })
    }

    func popoverWillShow(_ notification: Notification) {
        applySystemAppearanceToPopover()
        isPopoverOpen = true
        startTimer(interval: 2, leeway: 0.25, fullMode: true)
        startEventMonitors()
    }


    func popoverDidClose(_ notification: Notification) {
        isPopoverOpen = false
        stablePopoverHeightValue = 0
        stablePopoverPage = nil
        popoverSession += 1
        if suppressRestoreOnClose || isSleeping {
            lastClosedPage = .overview
            lastClosedAt = nil
            suppressRestoreOnClose = false
        } else {
            lastClosedPage = dashboard?.currentPage ?? .overview
            lastClosedAt = lastClosedPage == .overview ? nil : Date()
        }
        // Closing the popover cancels the speed test; reopening before
        // the child exits adopts the cancelling run (no overlap, no
        // stale Running state).
        NetworkDetailView.cancelActiveSpeedTest()
        includeDiskDetail.value = false
        includeMemoryProcesses.value = false
        setCPUDetailVisible(false)
        cancelWarmups()
        stopEventMonitors()
        popover.contentViewController = nil
        dashboard = nil
        _ = malloc_zone_pressure_relief(nil, 0)
        startTimer(interval: 2, leeway: 0.5, fullMode: false)
    }
}
