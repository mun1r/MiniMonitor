import AppKit
import CoreWLAN
import Darwin

// MARK: - App delegate & efficiency-core background polling
//
// Threading model, unchanged from the Objective-C version:
// - The sampler queue (serial, utility QoS) is the only place the C monitor
//   is touched, including CoreWLAN reads.
// - The main thread owns all UI state. Sampler results hop back to main.
// - `popoverSession` is bumped on every popover open/close and on sleep, so
//   an async completion from a previous open can never write into the
//   current dashboard or restart its timer.
// - `includeProcesses` is the one flag crossed between the two threads.

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var monitor: OpaquePointer?
    private let samplerQueue = DispatchQueue(label: "com.local.MiniMonitor.sampler", qos: .utility)

    private var dashboard: DashboardViewController?
    private var sampleTimer: DispatchSourceTimer?
    private var netWarmup: DispatchWorkItem?
    private var procWarmup: DispatchWorkItem?
    private var eventMonitor: Any?

    private var isPopoverOpen = false
    private var isSleeping = false
    private let includeProcesses = AtomicFlag()
    private let includeDiskDetail = AtomicFlag()
    private static let detailedMenuBarKey = "detailedMenuBar"
    /// Thin space between menu-bar metric groups: visibly tighter than a
    /// regular space while keeping CPU/temperature/source/power groups
    /// distinct. The width sample uses the same separator.
    private static let menuBarSeparator = "\u{2009}"

    private var detailedMenuBar = false
    private var menuBarHasTemp = false
    private var popoverSession = 0
    private var latestSnapshot: MMMonitorSnapshot?
    // In-memory only: reopening within 30 s restores the last detail
    // page (accidental close / quick check elsewhere). Wall-clock time
    // is used so sleep expires it; handleSleep also clears it outright.
    // The process drawer is never restored.
    private static let pageRestoreWindowSeconds: TimeInterval = 30
    private var lastClosedPage: DetailPage = .overview
    private var lastClosedAt: Date?
    private var lastMenuTitle = ""
    private var lastStatusAccessibilityValue = ""
    // Monitor-create retry state (sampler queue only for the attempt;
    // counters are touched there and in the launch block below).
    private var monitorCreateFailures = 0
    private var monitorCreateNextAttempt: Date?
    // Set when sleep begins with the popover open: closing it after
    // wake must not restore the pre-sleep page.
    private var suppressRestoreOnClose = false

    override init() {
        super.init()
        detailedMenuBar = UserDefaults.standard.bool(forKey: Self.detailedMenuBarKey)
    }

    deinit {
        cleanup()
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let image = Symbol.image(name: "waveform.path.ecg", size: 11, weight: .medium) {
                image.isTemplate = true
                button.image = image
                button.imagePosition = .imageLeading
                // Keep icon and title adjacent as one centered unit
                // instead of pinning the icon to the bezel edge and
                // spreading reserved-width slack between icon and text.
                button.imageHugsTitle = true
            }
            button.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            button.alignment = .center
            button.title = "N/A"
            button.toolTip = "MiniMonitor — click for system status, right-click for options"
            button.setAccessibilityLabel("MiniMonitor")
            button.setAccessibilityHelp("Opens the MiniMonitor popover. Right-click for options.")
            button.setAccessibilityValue("CPU unavailable")
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            updateStatusItemLength()
        }

        popover.behavior = .transient
        popover.delegate = self

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        // Display sleep is NOT system sleep: sampling/history keep going.
        for name in [NSWorkspace.willSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspaceCenter.addObserver(self, selector: #selector(handleSleep(_:)), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceCenter.addObserver(self, selector: #selector(handleWake(_:)), name: name, object: nil)
        }

        samplerQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = self.ensureMonitorAndSampleLight(force: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let snapshot {
                    self.latestSnapshot = snapshot
                    self.updateMenuBarTitle(with: snapshot)
                }
                // Timer runs even when create failed: it retries
                // creation with backoff instead of leaving fake
                // placeholders up forever. Popover opened before this
                // first sample landed keeps its full-mode timer.
                if !self.isPopoverOpen {
                    self.startTimer(interval: 2, leeway: 0.5, fullMode: false)
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NetworkDetailView.terminateActiveSpeedTestForQuit()
        cleanup()
        samplerQueue.sync {
            if let monitor = self.monitor {
                mm_monitor_destroy(monitor)
                self.monitor = nil
            }
        }
    }

    /// Sampler-queue only: create the monitor if needed (bounded
    /// backoff 2/4/8/16/30 s), then take a light sample. Nil means
    /// unavailable; UI keeps honest N/A placeholders and retries.
    private func ensureMonitorAndSampleLight(force: Bool)
        -> MMMonitorSnapshot? {
        if monitor == nil {
            if let next = monitorCreateNextAttempt, Date() < next {
                return nil
            }
            monitor = mm_monitor_create()
            if monitor == nil {
                monitorCreateFailures += 1
                let delay = min(30.0,
                                pow(2.0, Double(monitorCreateFailures)))
                monitorCreateNextAttempt = Date().addingTimeInterval(delay)
                return nil
            }
            monitorCreateFailures = 0
            monitorCreateNextAttempt = nil
        }
        guard let monitor else { return nil }
        var snap = MMMonitorSnapshot()
        mm_monitor_sample_light(
            monitor, force,
            Int32(ProcessInfo.processInfo.thermalState.rawValue), &snap)
        return snap
    }

    private func cleanup() {
        cancelWarmups()
        stopTimer()
        stopEventMonitor()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: Sleep / wake

    @objc private func handleSleep(_ notification: Notification) {
        isSleeping = true
        // A pre-sleep detail page is stale context after wake, however
        // short the sleep was.
        lastClosedPage = .overview
        lastClosedAt = nil
        suppressRestoreOnClose = isPopoverOpen
        popoverSession += 1
        // A speed test must not saturate the link across sleep or
        // present a pre-sleep run as fresh after wake.
        NetworkDetailView.cancelActiveSpeedTest()
        cancelWarmups()
        stopTimer()
    }

    @objc private func handleWake(_ notification: Notification) {
        guard isSleeping else { return }
        isSleeping = false
        let open = isPopoverOpen
        popoverSession += 1
        let session = popoverSession

        samplerQueue.async { [weak self] in
            guard let self else { return }
            if self.monitor == nil {
                self.monitorCreateNextAttempt = nil
                _ = self.ensureMonitorAndSampleLight(force: true)
            }
            guard let monitor = self.monitor else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isSleeping else { return }
                    self.startTimer(interval: 2, leeway: 0.5,
                                    fullMode: self.isPopoverOpen)
                }
                return
            }
            mm_monitor_handle_wake(monitor)
            var snap = MMMonitorSnapshot()
            let thermal = Int32(
                ProcessInfo.processInfo.thermalState.rawValue)
            if open {
                self.sampleWiFi()
                mm_monitor_sample_full(monitor, true, self.includeProcesses.value, true, thermal, &snap)
            } else {
                mm_monitor_sample_light(monitor, true, thermal, &snap)
            }
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping else { return }
                self.latestSnapshot = snapshot
                self.updateMenuBarTitle(with: snapshot)
                if self.isPopoverOpen, let dashboard = self.dashboard,
                   self.popoverSession == session {
                    dashboard.update(with: snapshot)
                    self.resizePopoverToFit()
                    self.startTimer(interval: 2, leeway: 0.25, fullMode: true)
                    self.scheduleNetWarmup(session: session)
                } else if !self.isPopoverOpen {
                    self.startTimer(interval: 2, leeway: 0.5, fullMode: false)
                }
            }
        }
    }

    // MARK: Sampling timer & warmups

    private func stopTimer() {
        sampleTimer?.cancel()
        sampleTimer = nil
    }

    private func startTimer(interval: TimeInterval, leeway: TimeInterval, fullMode: Bool) {
        stopTimer()
        guard !isSleeping else { return }

        let session = popoverSession
        let timer = DispatchSource.makeTimerSource(queue: samplerQueue)
        timer.schedule(deadline: .now() + max(interval, 0.25),
                       repeating: max(interval, 0.25),
                       leeway: .milliseconds(Int(max(leeway, 0.05) * 1000)))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.monitor == nil {
                guard let snapshot =
                    self.ensureMonitorAndSampleLight(force: true)
                else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isSleeping else { return }
                    self.latestSnapshot = snapshot
                    self.updateMenuBarTitle(with: snapshot)
                    if fullMode, self.isPopoverOpen,
                       let dashboard = self.dashboard,
                       self.popoverSession == session {
                        dashboard.update(with: snapshot)
                        self.resizePopoverToFit()
                    }
                }
                return
            }
            guard let monitor = self.monitor else { return }
            var snap = MMMonitorSnapshot()
            let thermal = Int32(
                ProcessInfo.processInfo.thermalState.rawValue)
            if fullMode {
                self.sampleWiFi()
                mm_monitor_sample_full(monitor, false, self.includeProcesses.value, true, thermal, &snap)
                if self.includeDiskDetail.value {
                    mm_monitor_sample_disk_detail(monitor, &snap)
                }
            } else {
                mm_monitor_sample_light(monitor, false, thermal, &snap)
            }
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping else { return }
                self.latestSnapshot = snapshot
                self.updateMenuBarTitle(with: snapshot)
                if fullMode, self.isPopoverOpen, let dashboard = self.dashboard,
                   self.popoverSession == session {
                    dashboard.update(with: snapshot)
                    self.resizePopoverToFit()
                }
            }
        }
        timer.resume()
        sampleTimer = timer
    }

    /// 0.5s after a baseline sample, refresh the network rate and overwrite
    /// the latest chart point in place. No extra point, no other baseline
    /// disturbed.
    private func scheduleNetWarmup(session: Int) {
        netWarmup?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let monitor = self.monitor else { return }
            var snap = MMMonitorSnapshot()
            mm_monitor_sample_network_warmup(monitor, &snap)
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPopoverOpen, !self.isSleeping,
                      self.popoverSession == session, let dashboard = self.dashboard else { return }
                self.latestSnapshot = snapshot
                dashboard.update(with: snapshot)
                self.resizePopoverToFit()
            }
        }
        netWarmup = work
        samplerQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Processes-only refresh 1.0s after baseline so initial top-CPU% is
    /// steadier than a 0.5s window without touching chart history or timer phase.
    private func scheduleProcWarmup(session: Int) {
        procWarmup?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let monitor = self.monitor, self.includeProcesses.value else { return }
            var snap = MMMonitorSnapshot()
            mm_monitor_sample_processes(monitor, &snap)
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPopoverOpen, !self.isSleeping,
                      self.popoverSession == session, let dashboard = self.dashboard else { return }
                self.latestSnapshot = snapshot
                dashboard.update(with: snapshot)
                self.resizePopoverToFit()
            }
        }
        procWarmup = work
        samplerQueue.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func cancelWarmups() {
        netWarmup?.cancel()
        netWarmup = nil
        procWarmup?.cancel()
        procWarmup = nil
    }

    /// CoreWLAN read; must run on the sampler queue (cross-process IPC must
    /// never block the main thread). No location permission needed for
    /// RSSI/noise/tx-rate.
    private func sampleWiFi() {
        autoreleasepool {
            guard let monitor = self.monitor else { return }
            guard let interface = CWWiFiClient.shared().interface() else {
                mm_monitor_record_wifi(monitor, false, false, 0, 0, 0, "")
                return
            }
            let powerOn = interface.powerOn()
            guard powerOn else {
                mm_monitor_record_wifi(monitor, false, false, 0, 0, 0,
                                       interface.interfaceName ?? "en0")
                return
            }
            let rssi = interface.rssiValue()
            let connected = rssi < 0
            mm_monitor_record_wifi(monitor, true, connected,
                                   Int32(rssi), Int32(interface.noiseMeasurement()),
                                   interface.transmitRate(),
                                   interface.interfaceName ?? "en0")
        }
    }

    // MARK: Event monitor (click outside closes the popover)

    private func startEventMonitor() {
        stopEventMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if self?.popover.isShown == true {
                self?.popover.performClose(nil)
            }
        }
    }

    private func stopEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    // MARK: Menu bar title

    /// Status-item width sized to typical sensor values on this Mac.
    /// CPU/temperature reserve two digits so ordinary digit changes do
    /// not move neighbouring menu-bar items; power reserves one integer
    /// digit (the usual idle/light-load range). A wider real title
    /// (100%, 100°C, ≥10 W, N/A) expands the item instead of truncating.
    private func updateStatusItemLength(for title: String? = nil) {
        guard let button = statusItem.button else { return }
        let font = button.font ?? .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let sep = Self.menuBarSeparator
        var sample = "99%"
        if detailedMenuBar {
            if menuBarHasTemp { sample += "\(sep)99°C" }
            // Source label is always present (Sys/SoC, or Pwr when
            // unavailable) so the wattage can never switch source
            // silently; all three labels are the same width.
            sample += "\(sep)Sys\(sep)9.9W"
        }
        var textWidth = sample.size(withAttributes: [.font: font]).width
        if let title {
            textWidth = max(textWidth, title.size(withAttributes: [.font: font]).width)
        }
        let imageWidth = button.image?.size.width ?? 0
        // 4 pt covers the icon/title adjacency plus a small edge
        // allowance; the previous 6 pt read as loose spacing.
        let targetLength = ceil(imageWidth + textWidth + 4)
        if statusItem.length != targetLength {
            statusItem.length = targetLength
        }
    }

    private func updateMenuBarTitle(with snapshot: MMMonitorSnapshot) {
        // Shared presentation: same source selection as overview/detail.
        let power = snapshot.powerPresentation
        // Menu-bar temperature is the hotter P/E cluster hotspot.
        let cpuTemp = snapshot.cpuHotspotTempC
        if (cpuTemp != nil) != menuBarHasTemp {
            menuBarHasTemp = cpuTemp != nil
            if detailedMenuBar { updateStatusItemLength() }
        }
        var title = snapshot.cpuAvailable ? format("%.0f%%", snapshot.cpuUsage) : "N/A"
        if detailedMenuBar {
            let sep = Self.menuBarSeparator
            if let cpuTemp {
                title += format("%@%.0f°C", sep, cpuTemp)
            }
            title += power.available
                ? format("%@%@%@%.1fW", sep, power.compactLabel, sep, power.watts)
                : "\(sep)\(power.compactLabel)\(sep)--W"
        }
        // VoiceOver gets the expanded meaning of the compact title;
        // the visible title itself is unchanged.
        var accessibilityValue = snapshot.cpuAvailable
            ? format("CPU %.0f percent", snapshot.cpuUsage)
            : "CPU unavailable"
        if detailedMenuBar {
            if let cpuTemp {
                accessibilityValue += format(", CPU hotspot %.0f degrees Celsius", cpuTemp)
            }
            accessibilityValue += power.available
                ? format(", %@ power %.1f watts", power.label, power.watts)
                : ", power unavailable"
        }
        if accessibilityValue != lastStatusAccessibilityValue {
            lastStatusAccessibilityValue = accessibilityValue
            statusItem.button?.setAccessibilityValue(accessibilityValue)
        }
        guard title != lastMenuTitle else { return }
        lastMenuTitle = title
        updateStatusItemLength(for: title)
        statusItem.button?.title = title
    }

    // MARK: Actions

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isRightClick {
            if popover.isShown { popover.performClose(nil) }
            showContextMenu(from: sender)
        } else {
            togglePopover(sender)
        }
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        _ = menu.addItem(withTitle: "Open MiniMonitor",
                     action: #selector(togglePopover(_:)), keyEquivalent: "")
        let modeTitle = "Detailed Menu Bar (Temp & Watt)"
        let modeItem = menu.addItem(withTitle: modeTitle,
                                    action: #selector(toggleMenuBarStyle), keyEquivalent: "")
        modeItem.state = detailedMenuBar ? .on : .off
        let needsApproval = LaunchAtLogin.needsApproval
        let loginTitle = needsApproval ? "Launch at Login (Approval Required)" : "Launch at Login"
        let loginItem = menu.addItem(withTitle: loginTitle,
                                     action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.state = LaunchAtLogin.isEnabled ? .on : (needsApproval ? .mixed : .off)
        _ = menu.addItem(withTitle: "Open Activity Monitor",
                     action: #selector(openActivityMonitor), keyEquivalent: "")
        menu.addItem(.separator())
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var versionTitle = "MiniMonitor \(version) (\(build))"
        if let marker = info?["MMBuildCommit"] as? String, !marker.isEmpty {
            versionTitle += " · \(marker)"
        }
        let versionItem = menu.addItem(withTitle: versionTitle,
                                       action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        _ = menu.addItem(withTitle: "Quit MiniMonitor",
                     action: #selector(quitApp), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: button.bounds.height + 4),
                   in: button)
    }

    @objc private func toggleMenuBarStyle() {
        detailedMenuBar.toggle()
        UserDefaults.standard.set(detailedMenuBar, forKey: Self.detailedMenuBarKey)
        lastMenuTitle = ""
        updateStatusItemLength()
        if let latestSnapshot = latestSnapshot {
            updateMenuBarTitle(with: latestSnapshot)
        }
        // No extra sample here: it would reset the CPU averaging window just
        // to redraw the title. The regular timer refreshes it within 2s.
    }

    @objc private func toggleLaunchAtLogin() {
        if LaunchAtLogin.needsApproval {
            LaunchAtLogin.openSystemSettings()
            return
        }
        do {
            try LaunchAtLogin.setEnabled(!LaunchAtLogin.isEnabled)
            if LaunchAtLogin.needsApproval {
                LaunchAtLogin.openSystemSettings()
            }
        } catch {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = "Could not change Launch at Login"
            alert.informativeText = "Move MiniMonitor.app to /Applications, then try again. "
                + "You can also add it manually in System Settings > General > "
                + "Login Items & Extensions.\n\n\(error.localizedDescription)"
            alert.addButton(withTitle: "Open Login Items Settings")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                LaunchAtLogin.openSystemSettings()
            }
        }
    }

    @objc private func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url,
                                           configuration: NSWorkspace.OpenConfiguration(),
                                           completionHandler: nil)
        if popover.isShown { popover.performClose(nil) }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func fittedPopoverSize(for dashboard: DashboardViewController) -> NSSize {
        let fitting = dashboard.preferredContentSizeForPopover
        let screenHeight = (statusItem.button?.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 768
        let maxHeight = floor(min(690, max(360, screenHeight - 36)))
        let needsScroll = fitting.height > maxHeight + 1
        dashboard.setVerticalScrollingEnabled(needsScroll)
        return NSSize(width: fitting.width, height: min(fitting.height, maxHeight))
    }

    private func resizePopoverToFit() {
        guard let dashboard = dashboard, popover.isShown else { return }
        let fitted = fittedPopoverSize(for: dashboard)
        if abs(fitted.width - popover.contentSize.width) > 0.5 ||
            abs(fitted.height - popover.contentSize.height) > 0.5 {
            popover.contentSize = fitted
        }
    }

    // MARK: Popover

    /// Sample on the sampler queue, then apply the snapshot on the main
    /// queue if this popover session is still the current one. `sample`
    /// returns nil to skip the refresh (e.g. its page/drawer was closed
    /// again before the sample ran); `Extra` carries any side result the
    /// refresh needs (the net-warmup flag on open).
    private func sampleAndRefresh<Extra>(
        session: Int,
        checkSleeping: Bool = false,
        sample: @escaping (OpaquePointer) -> (MMMonitorSnapshot, Extra)?,
        onRefresh: @escaping (MMMonitorSnapshot, Extra) -> Void
    ) {
        samplerQueue.async { [weak self] in
            guard let self else { return }
            if self.monitor == nil {
                _ = self.ensureMonitorAndSampleLight(force: true)
            }
            guard let monitor = self.monitor,
                  let (snapshot, extra) = sample(monitor) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPopoverOpen,
                      !checkSleeping || !self.isSleeping,
                      self.popoverSession == session,
                      let dashboard = self.dashboard else { return }
                self.latestSnapshot = snapshot
                dashboard.update(with: snapshot)
                self.resizePopoverToFit()
                onRefresh(snapshot, extra)
            }
        }
    }

    private func sampleAndRefresh(
        session: Int,
        checkSleeping: Bool = false,
        sample: @escaping (OpaquePointer) -> MMMonitorSnapshot?
    ) {
        sampleAndRefresh(
            session: session,
            checkSleeping: checkSleeping,
            sample: { monitor -> (MMMonitorSnapshot, Void)? in
                guard let snap = sample(monitor) else { return nil }
                return (snap, ())
            },
            onRefresh: { _, _ in }
        )
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }

        includeProcesses.value = false
        includeDiskDetail.value = false
        popoverSession += 1
        let session = popoverSession

        let viewController = DashboardViewController()
        viewController.onOpenActivityMonitor = { [weak self] in
            self?.openActivityMonitor()
        }
        viewController.onLayoutChanged = { [weak self] in
            self?.resizePopoverToFit()
        }
        viewController.onPageChanged = { [weak self] page in
            guard let self else { return }
            self.includeDiskDetail.value = (page == .disk)
            // Defense in depth: Dashboard already closes the drawer and
            // reports processes hidden before showing a detail page, but
            // the sampler flag is forced off here too so no timer or
            // warmup can request process syscalls for an invisible drawer.
            if page != .overview {
                self.includeProcesses.value = false
                self.procWarmup?.cancel()
                self.procWarmup = nil
            }
            guard self.isPopoverOpen, page == .disk else { return }
            let flag = self.includeDiskDetail
            self.sampleAndRefresh(session: self.popoverSession) { monitor in
                guard flag.value else { return nil }
                var snap = MMMonitorSnapshot()
                mm_monitor_sample_disk_detail(monitor, &snap)
                return snap
            }
        }
        viewController.onProcessesToggled = { [weak self] visible in
            guard let self else { return }
            let shouldSample = visible && self.dashboard?.currentPage == .overview
            self.includeProcesses.value = shouldSample
            self.procWarmup?.cancel()
            self.procWarmup = nil
            guard self.isPopoverOpen, shouldSample else { return }
            let currentSession = self.popoverSession
            let flag = self.includeProcesses
            // Processes only: no chart point, no timer re-phasing.
            self.sampleAndRefresh(session: currentSession) { monitor in
                guard flag.value else { return nil }
                var snap = MMMonitorSnapshot()
                mm_monitor_sample_processes(monitor, &snap)
                return snap
            }
            self.scheduleProcWarmup(session: currentSession)
        }

        dashboard = viewController
        popover.contentViewController = viewController
        popover.appearance = nil

        _ = viewController.view
        if let initial = latestSnapshot {
            // Instant first paint with the continuous 2-minute background history.
            viewController.update(with: initial)
        }
        // Restore a recently closed detail page. The drawer starts
        // closed in the fresh dashboard and showPage also forces it
        // closed, so no process sampling resumes invisibly.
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
        popover.contentSize = fittedPopoverSize(for: viewController)

        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // A restored Disk page samples I/O/SMART now (SMART throttle
        // still applies inside the sampler).
        viewController.requestCurrentPageRefresh()

        // Refresh UI-only sensors (CoreWLAN, IP, Disk) asynchronously without
        // resetting histories or pushing an off-cadence chart point.
        let procFlag = includeProcesses
        sampleAndRefresh(session: session, checkSleeping: true, sample: { [weak self] monitor in
            let needsNetWarmup = mm_monitor_needs_net_warmup(monitor)
            self?.sampleWiFi()
            var snap = MMMonitorSnapshot()
            mm_monitor_sample_full(monitor, true, procFlag.value, false, Int32(ProcessInfo.processInfo.thermalState.rawValue), &snap)
            return (snap, needsNetWarmup)
        }, onRefresh: { [weak self] snapshot, needsNetWarmup in
            guard let self else { return }
            self.updateMenuBarTitle(with: snapshot)
            if needsNetWarmup {
                self.scheduleNetWarmup(session: session)
            }
        })
    }

    func popoverWillShow(_ notification: Notification) {
        popover.appearance = nil
        isPopoverOpen = true
        startTimer(interval: 2, leeway: 0.25, fullMode: true)
        startEventMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        isPopoverOpen = false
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
        includeProcesses.value = false
        includeDiskDetail.value = false
        cancelWarmups()
        stopEventMonitor()
        popover.contentViewController = nil
        dashboard = nil
        _ = malloc_zone_pressure_relief(nil, 0)
        startTimer(interval: 2, leeway: 0.5, fullMode: false)
    }
}
