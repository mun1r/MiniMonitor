import AppKit
import CoreWLAN
import Darwin
import UserNotifications

// MARK: - App delegate & efficiency-core background polling
//
// Threading model, unchanged from the Objective-C version:
// - The sampler queue (serial, utility QoS) is the only place the C monitor
//   is touched, including CoreWLAN reads.
// - The main thread owns all UI state. Sampler results hop back to main.
// - `popoverSession` is bumped on every popover open/close and on sleep, so
//   an async completion from a previous open can never write into the
//   current dashboard or restart its timer.
// - `includeDiskDetail` and `alertsSamplingFlag` are the flags
//   crossed between the two threads (AtomicFlag).

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate,
    UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var monitor: OpaquePointer?
    private let samplerQueue = DispatchQueue(label: "com.local.MiniMonitor.sampler", qos: .utility)

    private var dashboard: DashboardViewController?
    private var sampleTimer: DispatchSourceTimer?
    private var netWarmup: DispatchWorkItem?
    private var eventMonitor: Any?

    private var isPopoverOpen = false
    private var isSleeping = false
    private let includeDiskDetail = AtomicFlag()
    private static let detailedMenuBarKey = "detailedMenuBar"
    private static let alertsEnabledKey = "alertsEnabled"
    /// Thin space between menu-bar metric groups: visibly tighter than a
    /// regular space while keeping CPU/download/upload groups distinct.
    /// The width sample uses the same separator.
    private static let menuBarSeparator = "\u{2009}"

    private var detailedMenuBar = false
    // Opt-in alerts (default off). `alertsEnabled` and `alertEngine`
    // are main-thread only; the sampler queue reads the atomic flag
    // to decide whether a background tick also refreshes the
    // network/disk/SMART inputs the light sample skips.
    private var alertsEnabled = false
    private let alertsSamplingFlag = AtomicFlag()
    private var alertEngine = AlertEngine()
    // Background ticks since launch, sampler queue only; drives the
    // alerts slow-refresh cadence in the timer handler.
    private var alertTickCount = 0
    private var popoverSession = 0
    private var latestSnapshot: MMMonitorSnapshot?
    // In-memory only: reopening within 30 s restores the last detail
    // page (accidental close / quick check elsewhere). Wall-clock time
    // is used so sleep expires it; handleSleep also clears it outright.
    private static let pageRestoreWindowSeconds: TimeInterval = 30
    private var lastClosedPage: DetailPage = .overview
    private var lastClosedAt: Date?
    private var lastMenuTitle = ""
    /// Applied popover height held stable for the current page;
    /// refresh ticks may grow it, never shrink it (see
    /// stablePopoverHeight). Reset on page/structural changes.
    private var stablePopoverHeightValue: CGFloat = 0
    private var stablePopoverPage: DetailPage?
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
        alertsEnabled = UserDefaults.standard.bool(forKey: Self.alertsEnabledKey)
        alertsSamplingFlag.value = alertsEnabled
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
        // Foreground presentation only; setting the delegate does
        // not request notification permission. That happens when
        // the user turns Alerts on.
        UNUserNotificationCenter.current().delegate = self
        reconcileAlertsAuthorization()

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
                    // Light sample: thermal/memory only; disk,
                    // network, and SMART baselines wait for a
                    // fresh sample instead of acting on stale data.
                    self.evaluateAlerts(with: snapshot,
                                        networkFresh: false,
                                        diskFresh: false,
                                        smartFresh: false)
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
        alertEngine.noteSleepWakeBoundary()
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
                mm_monitor_sample_full(monitor, true, true, thermal, &snap)
            } else {
                mm_monitor_sample_light(monitor, true, thermal, &snap)
            }
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping else { return }
                self.latestSnapshot = snapshot
                self.updateMenuBarTitle(with: snapshot)
                // A wake sample with the popover open is a full
                // sample; closed, it is light (thermal/memory
                // only). The engine's debounce, cleared at sleep,
                // keeps wake interface flaps from alerting.
                self.evaluateAlerts(with: snapshot,
                                    networkFresh: open,
                                    diskFresh: open,
                                    smartFresh: false)
                if self.isPopoverOpen, let dashboard = self.dashboard,
                   self.popoverSession == session {
                    dashboard.update(with: snapshot)
                    self.resizePopoverToFit(resetStableHeight: true)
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
                    self.evaluateAlerts(with: snapshot,
                                        networkFresh: false,
                                        diskFresh: false,
                                        smartFresh: false)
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
            // With alerts on and the popover closed, the light
            // sample never refreshes IP/disk/SMART, so one tick in
            // 15 (~30 s) becomes a full sample instead, and one in
            // 150 (~5 min) also samples disk detail for SMART (the
            // sampler's own 60 s SMART throttle still applies).
            // Only while opted in; the 2 s history grid is kept
            // because the full sample pushes history like the light
            // one. Freshness flags tell the alert engine which
            // inputs this tick actually refreshed.
            var slowRefresh = false
            var smartRefresh = false
            if !fullMode, self.alertsSamplingFlag.value {
                self.alertTickCount += 1
                slowRefresh = self.alertTickCount % 15 == 0
                smartRefresh = self.alertTickCount % 150 == 0
            }
            var smartFresh = false
            if fullMode || slowRefresh {
                self.sampleWiFi()
                mm_monitor_sample_full(monitor, false, true, thermal, &snap)
                if self.includeDiskDetail.value || smartRefresh {
                    mm_monitor_sample_disk_detail(monitor, &snap)
                    smartFresh = true
                }
            } else {
                mm_monitor_sample_light(monitor, false, thermal, &snap)
            }
            let snapshot = snap
            let networkFresh = fullMode || slowRefresh
            let diskFresh = networkFresh
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping else { return }
                self.latestSnapshot = snapshot
                self.updateMenuBarTitle(with: snapshot)
                self.evaluateAlerts(with: snapshot,
                                    networkFresh: networkFresh,
                                    diskFresh: diskFresh,
                                    smartFresh: smartFresh)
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

    private func cancelWarmups() {
        netWarmup?.cancel()
        netWarmup = nil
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

    /// Status-item width sized to typical values on this Mac. CPU
    /// reserves two digits and each network rate a one-integer-digit
    /// M value, so ordinary digit changes do not move neighbouring
    /// menu-bar items without reserving loose width for a saturated
    /// gigabit link in both directions. A wider real title (100%,
    /// 45.2M, N/A) expands the item instead of truncating.
    private func updateStatusItemLength(for title: String? = nil) {
        guard let button = statusItem.button else { return }
        let font = button.font ?? .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let sep = Self.menuBarSeparator
        var sample = "99%"
        if detailedMenuBar {
            sample += "\(sep)↓9.9M\(sep)↑9.9M"
        }
        var textWidth = sample.size(withAttributes: [.font: font]).width
        if let title {
            textWidth = max(textWidth, title.size(withAttributes: [.font: font]).width)
        }
        let imageWidth = button.image?.size.width ?? 0
        // 4 pt covers the icon/title adjacency plus a small edge
        // allowance; the previous 6 pt read as loose spacing.
        let measuredLength = ceil(imageWidth + textWidth + 4)
        // While the popover is anchored to this item, never shrink
        // it back after a wider title expanded it: the anchor (and
        // the whole popover) would jump on every such refresh.
        let targetLength = CGFloat(stableStatusItemLength(
            current: Double(statusItem.length),
            measured: Double(measuredLength),
            popoverOpen: isPopoverOpen || popover.isShown))
        if statusItem.length != targetLength {
            statusItem.length = targetLength
        }
    }

    private func updateMenuBarTitle(with snapshot: MMMonitorSnapshot) {
        var title = snapshot.cpuAvailable ? format("%.0f%%", snapshot.cpuUsage) : "N/A"
        // Detailed mode adds compact download/upload rates (per-second
        // unit implicit). Temperature and wattage live in the
        // overview/detail pages. Rates show only when the sampler
        // proves them; otherwise "--", never a fabricated 0.
        let ratesAvailable = snapshot.networkAvailable
            && snapshot.networkRateAvailable
        if detailedMenuBar {
            let sep = Self.menuBarSeparator
            title += ratesAvailable
                ? "\(sep)↓\(compactMenuBarRate(snapshot.netInBps))"
                    + "\(sep)↑\(compactMenuBarRate(snapshot.netOutBps))"
                : "\(sep)↓--\(sep)↑--"
        }
        // VoiceOver gets the expanded meaning of the compact title,
        // with full rate units; the visible title itself is unchanged.
        var accessibilityValue = snapshot.cpuAvailable
            ? format("CPU %.0f percent", snapshot.cpuUsage)
            : "CPU unavailable"
        if detailedMenuBar {
            accessibilityValue += ratesAvailable
                ? ", download \(formatRate(snapshot.netInBps))"
                    + ", upload \(formatRate(snapshot.netOutBps))"
                : ", network rate unavailable: "
                    + networkUnavailableLabel(snapshot.networkUnavailableReason)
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
            showOptionsMenu(anchoredTo: sender)
        } else {
            togglePopover(sender)
        }
    }

    /// The one options menu, shared by the status item's
    /// right-click and the popover header's gear button. Items and
    /// state are the same, except "Open MiniMonitor" is omitted
    /// while the popover is already open (the gear path), where it
    /// would only close the popover it was opened from.
    func showOptionsMenu(anchoredTo anchor: NSView) {
        let menu = NSMenu()
        if !popover.isShown {
            _ = menu.addItem(withTitle: "Open MiniMonitor",
                             action: #selector(togglePopover(_:)), keyEquivalent: "")
        }
        let modeTitle = "Detailed Menu Bar (Network)"
        let modeItem = menu.addItem(withTitle: modeTitle,
                                    action: #selector(toggleMenuBarStyle), keyEquivalent: "")
        modeItem.state = detailedMenuBar ? .on : .off
        let alertsItem = menu.addItem(withTitle: "Alerts",
                                      action: #selector(toggleAlerts),
                                      keyEquivalent: "")
        alertsItem.state = alertsEnabled ? .on : .off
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
        // Open on the next runloop turn, not inside the mouseUp
        // dispatch that triggered the action. The first gear click
        // after the popover opens is also the click that activates
        // the app / makes the popover key (cooperative activation:
        // NSApp.activate() at show time does not guarantee it), and
        // a menu whose tracking starts mid-activation is cancelled
        // immediately -- the menu flashed and vanished, while the
        // second click, with the app already active, worked. One
        // runloop turn lets activation settle first; this is an
        // event-cycle deferral, not a timed delay. Keyboard and
        // VoiceOver activation take the same path harmlessly.
        DispatchQueue.main.async { [weak self] in
            // The anchor can leave its window before this runs if
            // the popover closed in the same turn; a menu anchored
            // to a detached view has nowhere sensible to appear.
            guard self != nil, anchor.window != nil else { return }
            menu.popUp(positioning: nil,
                       at: NSPoint(x: 0, y: anchor.bounds.height + 4),
                       in: anchor)
        }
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

    // MARK: Opt-in alerts

    @objc private func toggleAlerts() {
        if alertsEnabled {
            setAlertsEnabled(false)
            return
        }
        // Turning on asks for notification permission in context.
        // A previous denial cannot be re-prompted, so that path
        // explains where to allow it instead of silently staying
        // off; already-authorized enables immediately.
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    self.setAlertsEnabled(true)
                case .denied:
                    self.showAlertsDeniedAlert()
                default:
                    center.requestAuthorization(
                        options: [.alert, .sound]) { [weak self] granted, _ in
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            if granted {
                                self.setAlertsEnabled(true)
                            } else {
                                self.showAlertsDeniedAlert()
                            }
                        }
                    }
                }
            }
        }
    }

    private func setAlertsEnabled(_ enabled: Bool) {
        alertsEnabled = enabled
        alertsSamplingFlag.value = enabled
        UserDefaults.standard.set(enabled, forKey: Self.alertsEnabledKey)
        // Enabling starts from silent SMART/network baselines; a
        // sustained thermal/memory/disk condition may still alert.
        alertEngine.reset()
    }

    /// If permission was revoked in System Settings while alerts
    /// were on, turn the toggle off at launch instead of keeping a
    /// state that can never deliver.
    private func reconcileAlertsAuthorization() {
        guard alertsEnabled else { return }
        UNUserNotificationCenter.current()
            .getNotificationSettings { [weak self] settings in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.alertsEnabled,
                          settings.authorizationStatus == .denied
                    else { return }
                    self.setAlertsEnabled(false)
                }
            }
    }

    private func showAlertsDeniedAlert() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Notifications are not allowed for MiniMonitor"
        alert.informativeText = "Alerts stay off. Allow notifications "
            + "for MiniMonitor in System Settings > Notifications, "
            + "then turn Alerts on again."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Feed one sampler snapshot to the pure alert engine and post
    /// a local notification per event. Main thread only. Inputs the
    /// tick did not refresh are passed as absent, never stale.
    private func evaluateAlerts(with snapshot: MMMonitorSnapshot,
                                networkFresh: Bool,
                                diskFresh: Bool,
                                smartFresh: Bool) {
        guard alertsEnabled, !isSleeping else { return }
        var sample = AlertSample(
            thermalRawValue: ProcessInfo.processInfo.thermalState.rawValue,
            memoryPressureRawValue: Int(snapshot.memoryPressure.rawValue),
            memoryPercent: snapshot.memoryAvailable
                ? snapshot.memoryPercent : nil,
            diskUsedPercent: nil,
            diskFreeGB: nil,
            smart: nil,
            network: nil)
        if diskFresh, snapshot.diskAvailable {
            sample.diskUsedPercent = snapshot.diskPercent
            sample.diskFreeGB = snapshot.diskFreeGB
        }
        if smartFresh, snapshot.hasSmart {
            sample.smart = AlertSmartState(
                statusOK: snapshot.smartStatusOK,
                mediaErrors: snapshot.smartMediaErrors)
        }
        if networkFresh, snapshot.networkIPLookupAvailable {
            sample.network = AlertNetworkState(
                ethConnected: snapshot.ethConnected,
                ethIPv4: Self.normalizedIPv4(snapshot.ethIPAddressText),
                wifiConnected: snapshot.wifiConnected,
                wifiIPv4: Self.normalizedIPv4(snapshot.wifiIPAddressText))
        }
        let events = alertEngine.evaluate(
            sample, now: ProcessInfo.processInfo.systemUptime)
        for event in events {
            postAlertNotification(event)
        }
    }

    /// The sampler's "-" no-address sentinel as an empty string.
    private static func normalizedIPv4(_ text: String) -> String {
        text == "-" ? "" : text
    }

    private func postAlertNotification(_ event: AlertEvent) {
        let content = UNMutableNotificationContent()
        content.title = "MiniMonitor"
        content.body = event.message
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "minimonitor-alert-\(event.category.rawValue)-"
                + UUID().uuidString,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(
                timeInterval: 1, repeats: false))
        UNUserNotificationCenter.current().add(
            request, withCompletionHandler: nil)
    }

    /// Show alerts as banners even while MiniMonitor is the active
    /// app (popover open); without this the system would deliver
    /// them silently to Notification Center only.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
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

    /// Refit after a refresh or a structural layout change.
    /// Ordinary refresh ticks (`resetStableHeight == false`) may
    /// only grow the applied height for the current page; a
    /// smaller fitting measurement is held until the page changes
    /// or a structural change (speed-test row) resets it. Width is
    /// constant by construction. This stops the grow/shrink
    /// oscillation that made the popover jitter every refresh.
    private func resizePopoverToFit(resetStableHeight: Bool = false) {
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

        includeDiskDetail.value = false
        popoverSession += 1
        let session = popoverSession

        let viewController = DashboardViewController()
        viewController.onOpenActivityMonitor = { [weak self] in
            self?.openActivityMonitor()
        }
        viewController.onOpenOptionsMenu = { [weak self] anchor in
            self?.showOptionsMenu(anchoredTo: anchor)
        }
        viewController.onLayoutChanged = { [weak self] in
            // Page changes and speed-test row height changes are
            // structural: allow the held height to reset.
            self?.resizePopoverToFit(resetStableHeight: true)
        }
        viewController.onPageChanged = { [weak self] page in
            guard let self else { return }
            self.includeDiskDetail.value = (page == .disk)
            guard self.isPopoverOpen, page == .disk else { return }
            let flag = self.includeDiskDetail
            self.sampleAndRefresh(session: self.popoverSession) { monitor in
                guard flag.value else { return nil }
                var snap = MMMonitorSnapshot()
                mm_monitor_sample_disk_detail(monitor, &snap)
                return snap
            }
        }

        dashboard = viewController
        popover.contentViewController = viewController
        popover.appearance = nil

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
            mm_monitor_sample_full(monitor, true, false, Int32(ProcessInfo.processInfo.thermalState.rawValue), &snap)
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
        stablePopoverHeightValue = 0
        stablePopoverPage = nil
        // Release the status-item length held while the popover was
        // anchored to it.
        updateStatusItemLength(for: lastMenuTitle.isEmpty
                               ? nil : lastMenuTitle)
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
        cancelWarmups()
        stopEventMonitor()
        popover.contentViewController = nil
        dashboard = nil
        _ = malloc_zone_pressure_relief(nil, 0)
        startTimer(interval: 2, leeway: 0.5, fullMode: false)
    }
}
