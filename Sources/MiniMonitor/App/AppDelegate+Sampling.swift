import AppKit
import CoreWLAN
import Darwin

// MARK: - Sampler queue, timer, warmups, and CPU detail state

extension AppDelegate {
    /// Sampler-queue only: create the monitor if needed (bounded
    /// backoff 2/4/8/16/30 s), then take a light sample. Nil means
    /// unavailable; UI keeps honest N/A placeholders and retries.
    func ensureMonitorAndSampleLight(force: Bool)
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

    // Main-thread page selection. Queue every exit before a later re-entry
    // can sample, so even rapid navigation establishes a fresh baseline.
    func setCPUDetailVisible(_ visible: Bool) {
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
    func syncCPUDetail(_ monitor: OpaquePointer,
                                  selection: (visible: Bool, revision: UInt64),
                                  fullMode: Bool) {
        if samplerCPUDetailRevision != selection.revision {
            mm_monitor_set_system_detail_visible(monitor, false)
            samplerCPUDetailRevision = selection.revision
        }
        mm_monitor_set_system_detail_visible(monitor, fullMode && selection.visible)
    }

    func snapshotWithoutCPUDetail(_ snapshot: MMMonitorSnapshot) -> MMMonitorSnapshot {
        var result = snapshot
        result.cpuCoreCount = 0
        result.loadAvgAvailable = false
        result.topProcessesAvailable = false
        result.topProcessCount = 0
        return result
    }

    func currentPageSnapshot(_ snapshot: MMMonitorSnapshot,
                                     revision: UInt64) -> MMMonitorSnapshot {
        let selection = includeCPUDetail.state
        return selection.visible && selection.revision == revision
            ? snapshot : snapshotWithoutCPUDetail(snapshot)
    }

    // MARK: Sampling timer & warmups

    func stopTimer() {
        timerGeneration += 1
        sampleTimer?.cancel()
        sampleTimer = nil
    }

    func startTimer(interval: TimeInterval, leeway: TimeInterval, fullMode: Bool) {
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
                    // Recovery is not a regular alert observation.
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
            let alertsSelection = self.alertsSamplingFlag.state
            var snap = MMMonitorSnapshot()
            let thermal = Int32(
                ProcessInfo.processInfo.thermalState.rawValue)
            let capture = alertsSelection.visible ? AlertCapture(
                revision: alertsSelection.revision,
                sampledAt: ProcessInfo.processInfo.systemUptime,
                thermalRawValue: Int(thermal)) : nil
            // Opt-in status refreshes: every 30 s in light mode, SMART
            // every 5 min in either mode (60 s internal throttle).
            // Start with real baselines on the first enabled tick.
            var slowRefresh = false
            var smartRefresh = false
            if alertsSelection.visible {
                slowRefresh = !fullMode && self.alertTickCount % 15 == 0
                smartRefresh = self.alertTickCount % 150 == 0
                self.alertTickCount = (self.alertTickCount + 1) % 150
            } else {
                self.alertTickCount = 0
            }

            let selection = self.includeCPUDetail.state
            self.syncCPUDetail(monitor, selection: selection, fullMode: fullMode)
            let diskDetailAtSample = fullMode && self.includeDiskDetail.value
            let memProcessesAtSample = fullMode && self.includeMemoryProcesses.value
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
            if memProcessesAtSample {
                mm_monitor_sample_memory_processes(monitor, false, &snap)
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
                self.evaluateAlerts(with: snapshot, capture: capture,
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
    func scheduleNetWarmup(session: Int) {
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

    func cancelWarmups() {
        netWarmup?.cancel()
        netWarmup = nil
    }

    /// CoreWLAN read; must run on the sampler queue (cross-process IPC must
    /// never block the main thread). No location permission needed for
    /// RSSI/noise/tx-rate.
    func sampleWiFi() {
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

    /// Sample on the sampler queue, then apply the snapshot on the main
    /// queue if this popover session is still the current one. `sample`
    /// returns nil to skip the refresh (e.g. its page was closed
    /// again before the sample ran); `Extra` carries any side result the
    /// refresh needs (the net-warmup flag on open).
    func sampleAndRefresh<Extra>(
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
}
