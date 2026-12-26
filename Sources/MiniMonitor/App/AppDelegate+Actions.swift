import AppKit
import UserNotifications

// MARK: - Actions, options menu, and opt-in alerts

extension AppDelegate {
    // MARK: Actions

    @objc func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        // Same routing as Vorssaint: a right-mouse-up opens the
        // options menu, anything else toggles the popover. No
        // suppression layers; they swallowed deliberate clicks.
        if NSApp.currentEvent?.type == .rightMouseUp {
            closePopover()
            showOptionsMenu(from: sender)
        } else {
            togglePopover(sender)
        }
    }

    private func showOptionsMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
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
        let keepAwakeItem = menu.addItem(withTitle: "Keep Awake",
                                        action: #selector(toggleKeepAwake),
                                        keyEquivalent: "")
        keepAwakeItem.state = keepAwake.isEnabled ? .on : .off
        keepAwakeItem.toolTip = "Prevent automatic system sleep. The display may still sleep."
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
    }

    @objc private func toggleKeepAwake() {
        keepAwake.toggle()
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
        guard alertsEnabled != enabled else { return }
        alertsEnabled = enabled
        alertsSamplingFlag.value = enabled && !isSleeping
        alertFreshness.reset()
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
    func reconcileAlertsAuthorization() {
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
    func evaluateAlerts(with snapshot: MMMonitorSnapshot,
                                capture: AlertCapture?,
                                networkFresh: Bool,
                                diskFresh: Bool,
                                smartFresh: Bool) {
        guard let capture, acceptAlertCapture(capture, regular: true) else { return }
        var sample = AlertSample(
            thermalRawValue: capture.thermalRawValue,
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
            sample, now: capture.sampledAt)
        for event in events {
            postAlertNotification(event)
        }
    }

    private func acceptAlertCapture(_ capture: AlertCapture, regular: Bool) -> Bool {
        guard alertsEnabled, !isSleeping else { return false }
        let selection = alertsSamplingFlag.state
        guard selection.visible else { return false }
        switch alertFreshness.accept(capture, revision: selection.revision,
                                    now: ProcessInfo.processInfo.systemUptime,
                                    regular: regular) {
        case .reject: return false
        case .acceptAfterGap: alertEngine.noteSleepWakeBoundary()
        case .accept: break
        }
        return true
    }

    func evaluateFreshSmart(with snapshot: MMMonitorSnapshot, capture: AlertCapture?) {
        guard let capture, snapshot.hasSmart,
              acceptAlertCapture(capture, regular: false) else { return }
        let smart = AlertSmartState(statusOK: snapshot.smartStatusOK,
                                    mediaErrors: snapshot.smartMediaErrors)
        if let event = alertEngine.evaluateSmart(smart, now: capture.sampledAt) {
            postAlertNotification(event)
        }
    }

    /// The sampler's "-" no-address sentinel as an empty string.
    private static func normalizedIPv4(_ text: String) -> String {
        text == "-" ? "" : text
    }

    func postAlertNotification(_ event: AlertEvent) {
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

    @objc func openActivityMonitor() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url,
                                           configuration: NSWorkspace.OpenConfiguration(),
                                           completionHandler: nil)
        closePopover()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

}
