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
// - `includeDiskDetail`, `includeCPUDetail` and `alertsSamplingFlag`
//   are the flags crossed between the two threads (AtomicFlag).

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate,
    NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var monitor: OpaquePointer?
    private let samplerQueue = DispatchQueue(label: "com.local.MiniMonitor.sampler", qos: .utility)

    private var dashboard: DashboardViewController?
    private var sampleTimer: DispatchSourceTimer?
    private var netWarmup: DispatchWorkItem?
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?

    private var isPopoverOpen = false
    // Desired visibility and transition phase; see PopoverToggleState.
    // Toggling from `popover.isShown` eats the reopen click while the
    // close animation is still running.
    private var popoverState = PopoverToggleState()
    // Set in `menuDidClose` when a plain left click on the status
    // button dismisses the options menu, so the popover can open as
    // soon as menu tracking ends instead of needing a second click.
    private var openPopoverAfterMenuClose = false
    // On macOS 27 the menu bar is drawn by a system process
    // (MenuBarAgent): a click on the status item is performed by
    // AppKit as a synthetic press, and the real mouse-down also
    // reaches the global event monitor. When a click on the icon
    // dismisses the options menu, menuDidClose already handles it
    // (open the popover, or just close the menu); the synthetic
    // status-button action for that same physical click must not
    // toggle a second time. Suppress it briefly, by click kind.
    private var suppressStatusActionIsRight: Bool?
    private var suppressStatusActionUntil: TimeInterval = 0
    private var lastStatusToggleUptime: TimeInterval = -1
    private var lastOutsideCloseUptime: TimeInterval = -1
    private var isSleeping = false
    private let includeDiskDetail = AtomicFlag()
    private let includeCPUDetail = AtomicFlag()
    private var samplerCPUDetailRevision: UInt64? // sampler queue only
    private static let alertsEnabledKey = "alertsEnabled"

    private var iconOnlyImage: NSImage?
    private var lastIconThermalRawValue: Int?
    private var lastIconAppearanceName: NSAppearance.Name?
    private var appearanceObservation: NSKeyValueObservation?
    // Opt-in alerts (default off). `alertsEnabled` and `alertEngine`
    // are main-thread only; the sampler queue reads the atomic flag
    // to decide whether a background tick also refreshes the
    // network/disk/SMART inputs the light sample skips.
    private var alertsEnabled = false
    private let alertsSamplingFlag = AtomicFlag()
    private var alertEngine = AlertEngine()
    // Opt-in alert ticks, sampler queue only; counts across popover
    // modes so SMART does not stop while a non-Disk page is open.
    private var alertTickCount = 0
    private var popoverSession = 0
    // Main-thread generation invalidates completion blocks from replaced
    // timers, including a tick already dispatched when sleep began.
    private var timerGeneration = 0
    private var latestSnapshot: MMMonitorSnapshot?
    // In-memory only: reopening within 30 s restores the last detail
    // page (accidental close / quick check elsewhere). Wall-clock time
    // is used so sleep expires it; handleSleep also clears it outright.
    private static let pageRestoreWindowSeconds: TimeInterval = 30
    private var lastClosedPage: DetailPage = .overview
    private var lastClosedAt: Date?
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
        alertsEnabled = UserDefaults.standard.bool(forKey: Self.alertsEnabledKey)
        alertsSamplingFlag.value = alertsEnabled
    }

    deinit {
        cleanup()
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let image = Symbol.image(name: "waveform.path.ecg", size: 13, weight: .medium) {
            image.isTemplate = false
            iconOnlyImage = image
        }
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.title = ""
            button.alignment = .center
            button.toolTip = "MiniMonitor — click for system status, right-click for options"
            button.setAccessibilityLabel("MiniMonitor")
            button.setAccessibilityHelp("Opens the MiniMonitor popover. Right-click for options.")
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            // Keep mouse-up only: on macOS 27 MenuBarAgent performs
            // the click on press with a synthetic down+up pair, so
            // adding .leftMouseDown here would fire the action twice
            // per click. Press-to-toggle already matches system
            // menu bar items.
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            applyMenuBarMode()
        }

        // MiniMonitor owns dismissal (outside-click monitors + Esc in
        // startEventMonitors, toggle state in popoverState). With
        // .transient, AppKit also closed the popover on the mouse-down
        // of the status-button click meant to toggle it, racing the
        // mouse-up action and eating the next open click.
        popover.behavior = .applicationDefined
        // Instant show/hide like system menu bar items (and
        // Vorssaint): the default popover animation makes a
        // close-then-reopen read as a double flicker and delays
        // the settled state the toggle logic reasons about.
        popover.animates = false
        popover.delegate = self
        applySystemAppearanceToPopover()
        // NSPopover's nil appearance defaults to vibrant light, while an
        // NSMenu follows its presenting view. Observe the app's effective
        // appearance so both surfaces stay in the system light/dark family,
        // including Auto transitions while the popover is open.
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            self?.applySystemAppearanceToPopover()
        }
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
        workspaceCenter.addObserver(
            self,
            selector: #selector(accessibilityDisplayOptionsDidChange(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(thermalStateDidChange(_:)),
            name: ProcessInfo.thermalStateDidChangeNotification,
            object: nil)

        let launchSession = popoverSession
        samplerQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = self.ensureMonitorAndSampleLight(force: true)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping,
                      self.popoverSession == launchSession else { return }
                if let snapshot {
                    self.latestSnapshot = snapshot
                    self.updateMenuBar(with: snapshot)
                    // Light sample: CPU/memory/network rates plus
                    // periodic total power, but no fresh disk/SMART
                    // or IP/configd lookup, so those alert baselines
                    // wait for a fresh sample instead of acting on
                    // stale data.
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
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        cancelWarmups()
        stopTimer()
        stopEventMonitors()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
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
        if let latestSnapshot {
            let cleared = snapshotWithoutCPUDetail(latestSnapshot)
            self.latestSnapshot = cleared
            if isPopoverOpen { dashboard?.update(with: cleared) }
        }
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
            self.alertTickCount = 0
            if self.monitor == nil {
                self.monitorCreateNextAttempt = nil
                _ = self.ensureMonitorAndSampleLight(force: true)
            }
            guard let monitor = self.monitor else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isSleeping,
                          self.popoverSession == session else { return }
                    self.startTimer(interval: 2, leeway: 0.5,
                                    fullMode: self.isPopoverOpen)
                }
                return
            }
            mm_monitor_handle_wake(monitor)
            let selection = self.includeCPUDetail.state
            self.syncCPUDetail(monitor, selection: selection, fullMode: open)
            var snap = MMMonitorSnapshot()
            let thermal = Int32(
                ProcessInfo.processInfo.thermalState.rawValue)
            if open {
                self.sampleWiFi()
                _ = mm_monitor_sample_full(monitor, true, true, thermal, &snap)
            } else {
                mm_monitor_sample_light(monitor, true, thermal, &snap)
            }
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping,
                      self.popoverSession == session else { return }
                let snapshot = self.currentPageSnapshot(snapshot, revision: selection.revision)
                self.latestSnapshot = snapshot
                self.updateMenuBar(with: snapshot)
                self.evaluateAlerts(with: snapshot,
                                    networkFresh: open,
                                    diskFresh: open,
                                    smartFresh: false)
                if self.isPopoverOpen, let dashboard = self.dashboard {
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

    // Main-thread page selection. Queue every exit before a later re-entry
    // can sample, so even rapid navigation establishes a fresh baseline.
    private func setCPUDetailVisible(_ visible: Bool) {
        guard includeCPUDetail.value != visible else { return }
        includeCPUDetail.value = visible
        if !visible {
            samplerQueue.async { [weak self] in
                guard let monitor = self?.monitor else { return }
                mm_monitor_set_system_detail_visible(monitor, false)
            }
            if let latestSnapshot {
                let cleared = snapshotWithoutCPUDetail(latestSnapshot)
                self.latestSnapshot = cleared
                dashboard?.update(with: cleared)
            }
        }
    }

    // A queued timer may start after a rapid page round trip, but before
    // its queued exit callback. Reset on the sampled revision as well.
    private func syncCPUDetail(_ monitor: OpaquePointer,
                                  selection: (visible: Bool, revision: UInt64),
                                  fullMode: Bool) {
        if samplerCPUDetailRevision != selection.revision {
            mm_monitor_set_system_detail_visible(monitor, false)
            samplerCPUDetailRevision = selection.revision
        }
        mm_monitor_set_system_detail_visible(monitor, fullMode && selection.visible)
    }

    private func snapshotWithoutCPUDetail(_ snapshot: MMMonitorSnapshot) -> MMMonitorSnapshot {
        var result = snapshot
        result.cpuCoreCount = 0
        result.loadAvgAvailable = false
        result.topProcessesAvailable = false
        result.topProcessCount = 0
        return result
    }

    private func currentPageSnapshot(_ snapshot: MMMonitorSnapshot,
                                     revision: UInt64) -> MMMonitorSnapshot {
        let selection = includeCPUDetail.state
        return selection.visible && selection.revision == revision
            ? snapshot : snapshotWithoutCPUDetail(snapshot)
    }

    // MARK: Sampling timer & warmups

    private func stopTimer() {
        timerGeneration += 1
        sampleTimer?.cancel()
        sampleTimer = nil
    }

    private func startTimer(interval: TimeInterval, leeway: TimeInterval, fullMode: Bool) {
        stopTimer()
        guard !isSleeping else { return }

        let session = popoverSession
        let generation = timerGeneration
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
                    guard let self, !self.isSleeping,
                          self.timerGeneration == generation else { return }
                    self.latestSnapshot = snapshot
                    self.updateMenuBar(with: snapshot)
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
            // Opt-in status refreshes: every 30 s in light mode, SMART
            // every 5 min in either mode (60 s internal throttle).
            // Start with real baselines on the first enabled tick.
            var slowRefresh = false
            var smartRefresh = false
            if self.alertsSamplingFlag.value {
                slowRefresh = !fullMode && self.alertTickCount % 15 == 0
                smartRefresh = self.alertTickCount % 150 == 0
                self.alertTickCount = (self.alertTickCount + 1) % 150
            } else {
                self.alertTickCount = 0
            }

            let selection = self.includeCPUDetail.state
            self.syncCPUDetail(monitor, selection: selection, fullMode: fullMode)
            let diskDetailAtSample = fullMode && self.includeDiskDetail.value
            var refresh = MMStatusRefresh()
            if fullMode {
                self.sampleWiFi()
                refresh = mm_monitor_sample_full(monitor, false, true, thermal, &snap)
            } else if slowRefresh {
                self.sampleWiFi()
                refresh = mm_monitor_sample_alerts(monitor, thermal, &snap)
            } else {
                mm_monitor_sample_light(monitor, false, thermal, &snap)
            }

            // SMART health does not need live I/O. Only sample disk I/O
            // when the Disk detail page is open.
            let smartFresh: Bool
            if diskDetailAtSample {
                smartFresh = mm_monitor_sample_disk_detail(monitor, &snap)
            } else if smartRefresh {
                smartFresh = mm_monitor_sample_smart(monitor, &snap)
            } else {
                smartFresh = false
            }
            let snapshot = snap
            let networkFresh = refresh.networkAttempted
            let diskFresh = refresh.diskAttempted
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSleeping,
                      self.timerGeneration == generation else { return }
                let snapshot = self.currentPageSnapshot(snapshot, revision: selection.revision)
                self.latestSnapshot = snapshot
                self.updateMenuBar(with: snapshot)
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
            let selection = self.includeCPUDetail.state
            self.syncCPUDetail(monitor, selection: selection, fullMode: true)
            mm_monitor_sample_network_warmup(monitor, &snap)
            let snapshot = snap
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPopoverOpen, !self.isSleeping,
                      self.popoverSession == session, let dashboard = self.dashboard else { return }
                let snapshot = self.currentPageSnapshot(snapshot, revision: selection.revision)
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
        ) { [weak self] _ in
            // The status item lives in the system menu bar process,
            // so its real mouse-down arrives here too. It is not an
            // outside click: the status-button action owns toggling.
            // Closing here as well made one click toggle twice.
            guard let self, !self.pointerInStatusButton() else { return }
            self.lastOutsideCloseUptime =
                ProcessInfo.processInfo.systemUptime
            self.closePopover()
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                // Esc (53) closes the popover and goes no further.
                if event.keyCode == 53 {
                    self.closePopover()
                    return nil
                }
                return event
            }
            if self.isEventInsidePopover(event)
                || self.isEventOnStatusButton(event) {
                return event
            }
            self.lastOutsideCloseUptime =
                ProcessInfo.processInfo.systemUptime
            self.closePopover()
            return event
        }
    }

    private func stopEventMonitors() {
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }

    private func isEventInsidePopover(_ event: NSEvent) -> Bool {
        guard let window = dashboard?.view.window
                ?? popover.contentViewController?.view.window else {
            return false
        }
        return event.window === window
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

    // MARK: Menu bar

    /// The ECG takes only its intrinsic width plus padding. Thermal
    /// transitions and accessibility symbols never resize the status item.
    private func applyMenuBarMode() {
        statusItem.length = CGFloat(iconOnlyMenuBarWidth(
            symbolWidth: iconOnlyImage.map { Double($0.size.width) }))
        updateMenuBarAccessibility(with: latestSnapshot)
        updateThermalIcon(force: true)
    }

    @objc private func accessibilityDisplayOptionsDidChange(
        _ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.updateThermalIcon(force: true)
        }
    }

    @objc private func thermalStateDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateMenuBarAccessibility(with: self.latestSnapshot)
            self.updateThermalIcon()
            if let latest = self.latestSnapshot, self.isPopoverOpen {
                self.dashboard?.update(with: latest)
                self.resizePopoverToFit()
            }
        }
    }

    /// Render an ECG by default, or a state-specific glyph for the system's
    /// Differentiate Without Color option. Both use the original icon canvas.
    private func renderThermalIconImage(thermalRawValue: Int,
                                        differentiateWithoutColor: Bool,
                                        increasedContrast: Bool,
                                        appearance: NSAppearance) -> NSImage? {
        guard let base = iconOnlyImage else { return nil }
        let symbolName = thermalIconSymbolName(rawValue: thermalRawValue,
                                               differentiateWithoutColor: differentiateWithoutColor)
        let source: NSImage
        if symbolName == "waveform.path.ecg" {
            source = base
        } else {
            guard let glyph = Symbol.image(name: symbolName, size: 13, weight: .medium)
            else { return nil }
            source = glyph
        }
        guard source.size.width > 0, source.size.height > 0 else { return nil }

        let image = NSImage(size: base.size, flipped: false) { rect in
            let scale = min(rect.width / source.size.width, rect.height / source.size.height)
            let size = NSSize(width: source.size.width * scale,
                              height: source.size.height * scale)
            let fitted = NSRect(x: rect.midX - size.width / 2,
                                y: rect.midY - size.height / 2,
                                width: size.width, height: size.height)
            // Use the status button's appearance (not the app/popover's).
            appearance.performAsCurrentDrawingAppearance {
                source.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 1.0)
                Theme.menuBarThermalIndicatorColor(rawValue: thermalRawValue,
                                                    increasedContrast: increasedContrast).setFill()
                rect.fill(using: .sourceIn)
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private func updateThermalIcon(force: Bool = false) {
        guard let button = statusItem.button else { return }
        let rawValue = ProcessInfo.processInfo.thermalState.rawValue
        let appearance = button.effectiveAppearance
        if !force && lastIconThermalRawValue == rawValue
            && lastIconAppearanceName == appearance.name {
            return
        }
        lastIconThermalRawValue = rawValue
        lastIconAppearanceName = appearance.name
        // Read accessibility settings only on a redraw (the workspace
        // notification forces one), not during every sample.
        let differentiate = Theme.differentiateWithoutColor
        let contrast = Theme.increaseContrast
        if let image = renderThermalIconImage(thermalRawValue: rawValue,
                                              differentiateWithoutColor: differentiate,
                                              increasedContrast: contrast,
                                              appearance: appearance) {
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = image
        } else {
            // Last-resort vector drawing stays icon-only. If color alone
            // is insufficient, distinct closed outlines remain identifiable.
            let fallback = NSImage(size: NSSize(width: 18, height: 14), flipped: false) { rect in
                appearance.performAsCurrentDrawingAppearance {
                    Theme.menuBarThermalIndicatorColor(rawValue: rawValue,
                                                        increasedContrast: contrast).setStroke()
                    let path = NSBezierPath()
                    path.lineWidth = 1.5
                    path.lineCapStyle = .round
                    path.lineJoinStyle = .round
                    let level = differentiate ? thermalIconLevel(rawValue: rawValue) : .nominal
                    switch level {
                    case .nominal:
                        path.move(to: NSPoint(x: 1, y: rect.midY))
                        path.line(to: NSPoint(x: 5, y: rect.midY))
                        path.line(to: NSPoint(x: 7, y: 11))
                        path.line(to: NSPoint(x: 10, y: 3))
                        path.line(to: NSPoint(x: 12, y: rect.midY))
                        path.line(to: NSPoint(x: 17, y: rect.midY))
                    case .fair:
                        path.append(NSBezierPath(ovalIn: NSRect(x: 4, y: 2, width: 10, height: 10)))
                    case .serious:
                        path.move(to: NSPoint(x: 9, y: 13))
                        path.line(to: NSPoint(x: 15, y: 7))
                        path.line(to: NSPoint(x: 9, y: 1))
                        path.line(to: NSPoint(x: 3, y: 7))
                        path.close()
                    case .critical:
                        path.move(to: NSPoint(x: 9, y: 13))
                        path.line(to: NSPoint(x: 16, y: 2))
                        path.line(to: NSPoint(x: 2, y: 2))
                        path.close()
                    case .unknown:
                        path.append(NSBezierPath(rect: NSRect(x: 4, y: 2, width: 10, height: 10)))
                    }
                    path.stroke()
                }
                return true
            }
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = fallback
        }
    }

    private func updateMenuBarAccessibility(with snapshot: MMMonitorSnapshot?) {
        let thermal = Theme.thermalStatus()
        var parts = ["Thermal state \(thermal.label)"]
        if let snapshot {
            let power = snapshot.powerPresentation
            parts.append(snapshot.cpuAvailable
                ? format("CPU %.0f percent", snapshot.cpuUsage) : "CPU unavailable")
            parts.append(snapshot.memoryAvailable
                ? format("Memory %.0f percent", snapshot.memoryPercent) : "Memory unavailable")
            parts.append(power.available
                ? format("%@ %.1f W", power.label, power.watts) : "Power unavailable")
        } else {
            parts.append("CPU, memory and power unavailable")
        }
        let accessibilityValue = parts.joined(separator: ", ")
        if accessibilityValue != lastStatusAccessibilityValue {
            lastStatusAccessibilityValue = accessibilityValue
            statusItem.button?.setAccessibilityValue(accessibilityValue)
        }
    }

    private func updateMenuBar(with snapshot: MMMonitorSnapshot) {
        updateMenuBarAccessibility(with: snapshot)
        updateThermalIcon()
    }

    /// Keep the popover in the same light/dark family as macOS and the
    /// right-click menu. The vibrant variants preserve NSPopover's native
    /// glass material; assigning nil would reset it to vibrant light even
    /// when the system is dark.
    private func applySystemAppearanceToPopover() {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let appearance = NSAppearance(named: isDark ? .vibrantDark : .vibrantLight)
        if popover.appearance?.name != appearance?.name {
            popover.appearance = appearance
        }
    }

    // MARK: Actions

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        // macOS 27 performs right clicks as ordinary clicks and the
        // synthetic event may look like a left click with empty
        // modifiers, so also ask the real mouse/modifier state: the
        // action runs on press, while the button is still held.
        let isRightClick = event?.type == .rightMouseUp
            || event?.type == .rightMouseDown
            || NSEvent.pressedMouseButtons & (1 << 1) != 0
            || NSEvent.modifierFlags.contains(.control)
            || event?.modifierFlags.contains(.control) == true
        if suppressStatusActionIsRight == isRightClick,
           ProcessInfo.processInfo.systemUptime
               < suppressStatusActionUntil {
            suppressStatusActionIsRight = nil
            return
        }
        suppressStatusActionIsRight = nil
        if isRightClick {
            closePopover()
            showOptionsMenu(from: sender)
        } else {
            let now = ProcessInfo.processInfo.systemUptime
            // One physical click can deliver this action twice:
            // MenuBarAgent's synthetic press, then the real release.
            // The gap is however long the button is held, so the
            // duplicate window has to cover a held click, not just
            // a quick one. A deliberate second toggle inside the
            // window is swallowed too; that is the lesser evil
            // against the popover flickering twice per click.
            if isDuplicateStatusClick(
                lastToggleUptime: lastStatusToggleUptime,
                nowUptime: now, window: 0.6) {
                return
            }
            // A click on the icon's edge can miss every geometry
            // test, so the outside-click monitor closes the popover
            // and this action would reopen it. The action only fires
            // for clicks on the icon, so an action landing after an
            // outside close within a held click is that same click:
            // the close already did the toggling.
            if isDuplicateStatusClick(
                lastToggleUptime: lastOutsideCloseUptime,
                nowUptime: now, window: 0.6) {
                lastOutsideCloseUptime = -1
                return
            }
            lastStatusToggleUptime = now
            togglePopover(sender)
        }
    }

    private func showOptionsMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.delegate = self
        openPopoverAfterMenuClose = false
        // Explicitly use the app/system appearance instead of inheriting
        // the status button's menu-bar appearance, which can differ from
        // the system light/dark setting.
        menu.appearance = NSApp.effectiveAppearance
        _ = menu.addItem(withTitle: "Open MiniMonitor",
                         action: #selector(togglePopover(_:)), keyEquivalent: "")
        let alertsItem = menu.addItem(withTitle: "Alerts",
                                      action: #selector(toggleAlerts),
                                      keyEquivalent: "")
        alertsItem.state = alertsEnabled ? .on : .off
        let needsApproval = LaunchAtLogin.needsApproval
        let loginTitle = needsApproval ? "Open at Login (Approval Required)" : "Open at Login"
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
        _ = menu.popUp(positioning: nil,
                       at: NSPoint(x: 0, y: button.bounds.height + 4),
                       in: button)
        // Menu tracking consumed the click that dismissed the menu.
        // If that click was a plain left click on the status button,
        // it meant "show the popover", so open it now that tracking
        // has ended instead of making the user click again.
        if openPopoverAfterMenuClose {
            openPopoverAfterMenuClose = false
            openPopover()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        // NSMenuDelegate has menuWillOpen/menuDidClose, no
        // menuWillClose. Local event monitors are not called during
        // menu tracking, so infer the dismissing click from the
        // buttons still held, the current event, and the pointer
        // position. By didClose the click may already be released,
        // so mouse-up counts as evidence too; the pointer position
        // separates a click on the status button from selecting a
        // menu item, and Esc has no mouse event at all. Right-click
        // and Control-click are excluded by the pure decision in
        // shouldOpenPopoverAfterMenuClose.
        let pressed = NSEvent.pressedMouseButtons
        let currentType = NSApp.currentEvent?.type
        let leftMouseDown = pressed & 1 != 0
            || currentType == .leftMouseDown
            || currentType == .leftMouseUp
        let rightMouseDown = pressed & 2 != 0
            || currentType == .rightMouseDown
            || currentType == .rightMouseUp
        let controlDown = NSEvent.modifierFlags.contains(.control)
        let pointerInStatusButton = pointerInStatusButton()
        if pointerInStatusButton, leftMouseDown || rightMouseDown {
            // This physical click dismissed the menu and is handled
            // here; swallow the synthetic status-button action for
            // the same click so it does not toggle a second time.
            suppressStatusActionIsRight = rightMouseDown || controlDown
            suppressStatusActionUntil =
                ProcessInfo.processInfo.systemUptime + 0.4
        }
        openPopoverAfterMenuClose = shouldOpenPopoverAfterMenuClose(
            leftMouseDown: leftMouseDown,
            rightMouseDown: rightMouseDown,
            controlDown: controlDown,
            pointerInStatusButton: pointerInStatusButton)
        if openPopoverAfterMenuClose {
            // showOptionsMenu also checks this flag right after
            // popUp returns. Whichever runs first opens the popover
            // and clears the flag; this async fallback covers
            // menuDidClose arriving after popUp has already returned.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.openPopoverAfterMenuClose else {
                    return
                }
                self.openPopoverAfterMenuClose = false
                self.openPopover()
            }
        }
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
        // Reset the queue-owned cadence even if off/on happens between
        // timer ticks. The first enabled tick requests status/SMART
        // baselines, subject to the existing SMART attempt throttle.
        samplerQueue.async { [weak self] in
            self?.alertTickCount = 0
        }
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
        sample.networkLookupFailed = networkFresh && !snapshot.networkIPLookupAvailable
        sample.diskLookupFailed = diskFresh && (!snapshot.diskAvailable || !snapshot.diskPercent.isFinite)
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
            alert.messageText = "Could not change Open at Login"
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
        closePopover()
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
    /// returns nil to skip the refresh (e.g. its page was closed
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
            let selection = self.includeCPUDetail.state
            guard let monitor = self.monitor else { return }
            self.syncCPUDetail(monitor, selection: selection, fullMode: true)
            guard let (snapshot, extra) = sample(monitor) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPopoverOpen,
                      !checkSleeping || !self.isSleeping,
                      self.popoverSession == session,
                      let dashboard = self.dashboard else { return }
                let snapshot = self.currentPageSnapshot(snapshot, revision: selection.revision)
                self.latestSnapshot = snapshot
                dashboard.update(with: snapshot)
                self.resizePopoverToFit()
                onRefresh(snapshot, extra)
            }
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        performPopoverAction(popoverState.requestToggle())
    }

    private func openPopover() {
        performPopoverAction(popoverState.requestOpen())
    }

    private func closePopover() {
        performPopoverAction(popoverState.requestClose())
    }

    private func performPopoverAction(_ action: PopoverToggleState.Action) {
        switch action {
        case .none:
            break
        case .show:
            showPopover()
        case .close:
            popover.performClose(nil)
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }

        includeDiskDetail.value = false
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
            self.setCPUDetailVisible(page == .cpu)
            guard self.isPopoverOpen, page == .disk else { return }
            let flag = self.includeDiskDetail
            self.sampleAndRefresh(session: self.popoverSession, sample: { monitor -> (MMMonitorSnapshot, Bool)? in
                guard flag.value else { return nil }
                var snap = MMMonitorSnapshot()
                let smartFresh = mm_monitor_sample_disk_detail(monitor, &snap)
                return (snap, smartFresh)
            }, onRefresh: { [weak self] snapshot, smartFresh in
                // Off-cadence page refreshes must not advance thermal,
                // memory, network or capacity debounce. SMART has no
                // sustained counter, so deliver its actual observation.
                guard let self, self.alertsEnabled, smartFresh, snapshot.hasSmart,
                      !self.isSleeping else { return }
                let smart = AlertSmartState(statusOK: snapshot.smartStatusOK,
                                            mediaErrors: snapshot.smartMediaErrors)
                if let event = self.alertEngine.evaluateSmart(
                    smart, now: ProcessInfo.processInfo.systemUptime) {
                    self.postAlertNotification(event)
                }
            })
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
        popoverState.willShow()
        applySystemAppearanceToPopover()
        isPopoverOpen = true
        startTimer(interval: 2, leeway: 0.25, fullMode: true)
        startEventMonitors()
    }

    func popoverDidShow(_ notification: Notification) {
        performPopoverAction(popoverState.didShow())
    }

    func popoverWillClose(_ notification: Notification) {
        popoverState.willClose()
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
        setCPUDetailVisible(false)
        cancelWarmups()
        stopEventMonitors()
        popover.contentViewController = nil
        dashboard = nil
        _ = malloc_zone_pressure_relief(nil, 0)
        startTimer(interval: 2, leeway: 0.5, fullMode: false)
        // A reopen requested while the close animation was running
        // is queued in popoverState and shows now, so that click
        // still counts as the one click that opens the popover.
        performPopoverAction(popoverState.didClose())
    }
}
