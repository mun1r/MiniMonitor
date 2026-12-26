import AppKit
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
    UNUserNotificationCenterDelegate {
    var statusItem: NSStatusItem!
    let popover = NSPopover()
    let keepAwake = KeepAwake()
    var monitor: OpaquePointer?
    let samplerQueue = DispatchQueue(label: "com.local.MiniMonitor.sampler", qos: .utility)

    var dashboard: DashboardViewController?
    var sampleTimer: DispatchSourceTimer?
    var netWarmup: DispatchWorkItem?
    var globalEventMonitor: Any?
    var localEventMonitor: Any?

    var isPopoverOpen = false
    var isSleeping = false
    let includeDiskDetail = AtomicFlag()
    let includeCPUDetail = AtomicFlag()
    let includeMemoryProcesses = AtomicFlag()
    var samplerCPUDetailRevision: UInt64? // sampler queue only
    static let alertsEnabledKey = "alertsEnabled"

    var iconOnlyImage: NSImage?
    var lastIconThermalRawValue: Int?
    var lastIconAppearanceName: NSAppearance.Name?
    private var appearanceObservation: NSKeyValueObservation?
    // Opt-in alerts (default off). `alertsEnabled` and `alertEngine`
    // are main-thread only; the sampler queue reads the atomic flag
    // to decide whether a background tick also refreshes the
    // network/disk/SMART inputs the light sample skips.
    var alertsEnabled = false
    let alertsSamplingFlag = AtomicFlag()
    var alertEngine = AlertEngine()
    var alertFreshness = AlertFreshnessGate()
    // Opt-in alert ticks, sampler queue only; counts across popover
    // modes so SMART does not stop while a non-Disk page is open.
    var alertTickCount = 0
    var popoverSession = 0
    // Main-thread generation invalidates completion blocks from replaced
    // timers, including a tick already dispatched when sleep began.
    var timerGeneration = 0
    var latestSnapshot: MMMonitorSnapshot?
    // In-memory only: reopening within 30 s restores the last detail
    // page (accidental close / quick check elsewhere). Wall-clock time
    // is used so sleep expires it; handleSleep also clears it outright.
    static let pageRestoreWindowSeconds: TimeInterval = 30
    var lastClosedPage: DetailPage = .overview
    var lastClosedAt: Date?
    /// Applied popover height held stable for the current page;
    /// refresh ticks may grow it, never shrink it (see
    /// stablePopoverHeight). Reset on page/structural changes.
    var stablePopoverHeightValue: CGFloat = 0
    var stablePopoverPage: DetailPage?
    var lastStatusAccessibilityValue = ""
    // Monitor-create retry state (sampler queue only for the attempt;
    // counters are touched there and in the launch block below).
    var monitorCreateFailures = 0
    var monitorCreateNextAttempt: Date?
    // Set when sleep begins with the popover open: closing it after
    // wake must not restore the pre-sleep page.
    var suppressRestoreOnClose = false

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
        if let image = Symbol.image(name: "waveform.path.ecg", size: 13, weight: .semibold) {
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
        // startEventMonitors, toggle from popover.isShown). With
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
                    // Startup samples update the UI only; the timer
                    // establishes the first fresh alert baselines.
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

    private func cleanup() {
        keepAwake.setEnabled(false)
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
        alertsSamplingFlag.value = false
        alertFreshness.reset()
        // A pre-sleep detail page is stale context after wake, however
        // short the sleep was.
        lastClosedPage = .overview
        lastClosedAt = nil
        suppressRestoreOnClose = isPopoverOpen
        includeMemoryProcesses.value = false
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
        alertsSamplingFlag.value = alertsEnabled
        alertFreshness.reset()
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
                // Wake refreshes the UI. The first regular tick
                // supplies actual status-attempt flags to alerts.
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
}
