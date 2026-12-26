import Foundation

// MARK: - Opt-in alerts decision engine
//
// Pure state machine behind the Alerts toggle: AppDelegate feeds it
// one sample per sampler tick (values + a monotonic timestamp) and
// posts a local notification for each returned event. No AppKit or
// UserNotifications types here, so tests/test_pure.swift covers the
// anti-spam rules directly.
//
// Rules, per category:
// - Sustained conditions (thermal, memory pressure, disk) must hold
//   for several consecutive samples before firing, fire once per
//   episode, and re-arm only after the condition clears (disk has a
//   hysteresis band: alert at >= 90% used, re-arm below 85%).
// - A per-category cooldown suppresses repeats even across episodes;
//   escalation to a higher severity than the last alert bypasses it.
// - Change conditions (SMART, network) take the first fresh sample
//   as a silent baseline, so enabling alerts (or launching with them
//   on) never alerts about the state that was already there. A new
//   network state must also stay stable for several fresh samples
//   (debounce), so sleep/wake interface flaps do not alert.
// - A nil disk/SMART/network input means "not freshly sampled this
//   tick" (background light sampling does not refresh them); the
//   engine leaves that category untouched instead of acting on
//   stale values. Unknown thermal/memory readings reset the
//   consecutive count without re-arming an episode.

// Captured on the serial sampler queue, never reconstructed during UI delivery.
struct AlertCapture {
    let revision: UInt64
    let sampledAt: Double
    let thermalRawValue: Int
}

struct AlertFreshnessGate {
    enum Decision: Equatable { case reject, accept, acceptAfterGap }
    // Allow normal 2 s timer leeway and one missed tick, but not a backlog.
    static let maximumAge = 6.5
    private var lastAcceptedAt: Double?
    private var lastRegularAt: Double?

    init() {}

    mutating func reset() { self = AlertFreshnessGate() }

    mutating func accept(_ capture: AlertCapture?, revision: UInt64,
                         now: Double, regular: Bool) -> Decision {
        guard let capture, capture.revision == revision,
              capture.sampledAt.isFinite, now.isFinite,
              capture.sampledAt >= 0, capture.sampledAt <= now,
              now - capture.sampledAt <= Self.maximumAge,
              lastAcceptedAt.map({ capture.sampledAt > $0 }) ?? true
        else { return .reject }

        lastAcceptedAt = capture.sampledAt
        guard regular else { return .accept }
        let gap = lastRegularAt.map {
            capture.sampledAt - $0 > Self.maximumAge
        } ?? false
        lastRegularAt = capture.sampledAt
        return gap ? .acceptAfterGap : .accept
    }
}

enum AlertCategory: String, Equatable {
    case thermal
    case memoryPressure
    case diskFull
    case smart
    case network
}

struct AlertEvent: Equatable {
    let category: AlertCategory
    /// 1 = warning level, 2 = critical/escalated level.
    let severity: Int
    let message: String
}

struct AlertSmartState: Equatable {
    let statusOK: Bool
    let mediaErrors: UInt64
}

struct AlertNetworkState: Equatable {
    let ethConnected: Bool
    /// Empty when Ethernet has no IPv4 address.
    let ethIPv4: String
    let wifiConnected: Bool
    /// Empty when Wi-Fi has no IPv4 address.
    let wifiIPv4: String
}

struct AlertSample {
    /// ProcessInfo.ThermalState raw value (nominal 0, fair 1,
    /// serious 2, critical 3); negative when unknown.
    var thermalRawValue: Int
    /// MMMemoryPressure raw value (unknown 0, normal 1, warning 2,
    /// critical 4).
    var memoryPressureRawValue: Int
    /// Memory used percent for the message, when available.
    var memoryPercent: Double?
    /// Startup-disk used percent, only on ticks that refreshed it.
    var diskUsedPercent: Double?
    var diskFreeGB: Double?
    /// Internal-SSD SMART, only on ticks that sampled it.
    var smart: AlertSmartState?
    /// Ethernet/Wi-Fi state, only on ticks that refreshed it and
    /// only when the address lookup succeeded.
    var network: AlertNetworkState?
    /// True when an attempted lookup failed. Nil without an attempt is
    /// simply a skipped status tick, not evidence of a network flap.
    var networkLookupFailed = false
    /// Analogous distinction for a failed volume-capacity read.
    var diskLookupFailed = false
}

struct AlertEngine {
    // Consecutive-sample requirements. Sampler ticks are ~2 s, so
    // thermal is ~6 s sustained and memory pressure ~30 s; disk and
    // network fresh samples arrive every ~30 s in the background
    // (IP ~15 s, capacity ~30 s while the popover is open), so
    // their counts are anti-glitch/debounce bounds, not precise durations.
    static let thermalRequiredSamples = 3
    static let memoryRequiredSamples = 15
    static let diskRequiredSamples = 3
    static let networkStableSamples = 3
    static let diskAlertPercent = 90.0
    static let diskCriticalPercent = 97.0
    static let diskRearmPercent = 85.0
    static let thermalCooldownSeconds = 1800.0
    static let memoryCooldownSeconds = 1800.0
    static let diskCooldownSeconds = 43200.0
    static let smartCooldownSeconds = 86400.0
    static let networkCooldownSeconds = 600.0

    private struct SustainedState {
        var runLevel = 0
        var consecutive = 0
        /// Severity already alerted in the current episode.
        var alertedLevel = 0
        /// Severity of the most recent alert, kept across episodes
        /// so escalation can bypass the cooldown.
        var lastAlertLevel = 0
        var lastAlertAt: Double?
    }

    private var thermal = SustainedState()
    private var memory = SustainedState()
    private var disk = SustainedState()
    private var smartBaseline: AlertSmartState?
    private var smartLastAlertAt: Double?
    private var networkBaseline: AlertNetworkState?
    private var networkPending: AlertNetworkState?
    private var networkPendingCount = 0
    private var networkLastAlertAt: Double?

    // Explicit: the synthesized memberwise initializer would be
    // private because of the private state above, and AppDelegate
    // needs to create the engine.
    init() {}

    /// Forget everything: enabling alerts starts from silent
    /// baselines, while a condition that is already bad (thermal,
    /// memory, disk) may still alert once its sustained-sample
    /// requirement is met.
    mutating func reset() {
        self = AlertEngine()
    }

    /// Sleep/wake boundary: drop in-progress consecutive/debounce
    /// counts so pre-sleep samples cannot combine with post-wake
    /// ones, but keep baselines, episode state, and cooldowns.
    mutating func noteSleepWakeBoundary() {
        thermal.runLevel = 0
        thermal.consecutive = 0
        memory.runLevel = 0
        memory.consecutive = 0
        disk.runLevel = 0
        disk.consecutive = 0
        networkPending = nil
        networkPendingCount = 0
    }

    mutating func evaluate(_ sample: AlertSample, now: Double)
        -> [AlertEvent] {
        var events: [AlertEvent] = []
        if let event = evaluateThermal(sample.thermalRawValue, now: now) {
            events.append(event)
        }
        if let event = evaluateMemory(sample, now: now) {
            events.append(event)
        }
        if let event = evaluateDisk(sample, now: now) {
            events.append(event)
        }
        if let event = evaluateSmart(sample.smart, now: now) {
            events.append(event)
        }
        if sample.networkLookupFailed {
            networkPending = nil
            networkPendingCount = 0
        } else if let network = sample.network,
                  let event = evaluateNetwork(network, now: now) {
            events.append(event)
        }
        return events
    }

    /// Shared sustained-condition step. `level` 0 means the
    /// condition cleared (re-arm); a negative level means unknown
    /// (reset the run, keep the episode). Returns the severity to
    /// alert at, or nil.
    private func sustainedStep(_ state: inout SustainedState,
                               level: Int,
                               requiredSamples: Int,
                               cooldownSeconds: Double,
                               now: Double) -> Int? {
        if level < 0 {
            state.runLevel = 0
            state.consecutive = 0
            return nil
        }
        if level == 0 {
            state.runLevel = 0
            state.consecutive = 0
            state.alertedLevel = 0
            return nil
        }
        if level == state.runLevel {
            state.consecutive += 1
        } else {
            state.runLevel = level
            state.consecutive = 1
        }
        guard state.consecutive >= requiredSamples,
              level > state.alertedLevel else { return nil }
        let cooldownElapsed = state.lastAlertAt.map {
            now - $0 >= cooldownSeconds
        } ?? true
        guard cooldownElapsed || level > state.lastAlertLevel
        else { return nil }
        state.alertedLevel = level
        state.lastAlertLevel = level
        state.lastAlertAt = now
        return level
    }

    private mutating func evaluateThermal(_ rawValue: Int,
                                          now: Double) -> AlertEvent? {
        // Fair (1) is not an alert condition; it re-arms like
        // nominal. Serious = severity 1, Critical = severity 2.
        let level: Int
        switch rawValue {
        case 2: level = 1
        case 3: level = 2
        case 0, 1: level = 0
        default: level = -1
        }
        guard let severity = sustainedStep(
            &thermal, level: level,
            requiredSamples: Self.thermalRequiredSamples,
            cooldownSeconds: Self.thermalCooldownSeconds,
            now: now) else { return nil }
        let stateName = severity >= 2 ? "Critical" : "Serious"
        return AlertEvent(
            category: .thermal, severity: severity,
            message: "Thermal state is \(stateName). "
                + "The Mac is running hot.")
    }

    private mutating func evaluateMemory(_ sample: AlertSample,
                                         now: Double) -> AlertEvent? {
        let level: Int
        switch sample.memoryPressureRawValue {
        case 2: level = 1
        case 4: level = 2
        case 1: level = 0
        default: level = -1
        }
        guard let severity = sustainedStep(
            &memory, level: level,
            requiredSamples: Self.memoryRequiredSamples,
            cooldownSeconds: Self.memoryCooldownSeconds,
            now: now) else { return nil }
        let stateName = severity >= 2 ? "Critical" : "Warning"
        var message = "Memory pressure is \(stateName) and staying there."
        if let percent = sample.memoryPercent, percent.isFinite {
            message += format(" Memory is %.0f%% used.", percent)
        }
        return AlertEvent(category: .memoryPressure,
                          severity: severity, message: message)
    }

    private mutating func evaluateDisk(_ sample: AlertSample,
                                       now: Double) -> AlertEvent? {
        if sample.diskLookupFailed {
            disk.runLevel = 0
            disk.consecutive = 0
            return nil
        }
        guard let percent = sample.diskUsedPercent,
              percent.isFinite else { return nil }
        if percent < Self.diskRearmPercent {
            // Below the hysteresis band: re-arm.
            _ = sustainedStep(
                &disk, level: 0,
                requiredSamples: Self.diskRequiredSamples,
                cooldownSeconds: Self.diskCooldownSeconds,
                now: now)
            return nil
        }
        if percent < Self.diskAlertPercent {
            // Hysteresis band: neither alert nor re-arm; only the
            // consecutive run resets.
            disk.runLevel = 0
            disk.consecutive = 0
            return nil
        }
        let level = percent >= Self.diskCriticalPercent ? 2 : 1
        guard let severity = sustainedStep(
            &disk, level: level,
            requiredSamples: Self.diskRequiredSamples,
            cooldownSeconds: Self.diskCooldownSeconds,
            now: now) else { return nil }
        var message = format("Startup disk is %.0f%% full.", percent)
        if let freeGB = sample.diskFreeGB, freeGB.isFinite {
            message += format(" %.1f GB available.", freeGB)
        }
        return AlertEvent(category: .diskFull, severity: severity,
                          message: message)
    }

    // Also called by a fresh off-cadence SMART-only page refresh.
    mutating func evaluateSmart(_ smart: AlertSmartState?,
                                now: Double) -> AlertEvent? {
        guard let smart else { return nil }
        guard let baseline = smartBaseline else {
            smartBaseline = smart
            return nil
        }
        let errorsIncreased = smart.mediaErrors > baseline.mediaErrors
        let statusWorsened = baseline.statusOK && !smart.statusOK
        // Always track the latest reading, so each further
        // worsening is its own event (subject to the cooldown) and
        // a suppressed worsening is not replayed later.
        smartBaseline = smart
        guard errorsIncreased || statusWorsened else { return nil }
        let cooldownElapsed = smartLastAlertAt.map {
            now - $0 >= Self.smartCooldownSeconds
        } ?? true
        guard cooldownElapsed else { return nil }
        smartLastAlertAt = now
        let message = errorsIncreased
            ? "Internal SSD media errors increased to "
                + "\(smart.mediaErrors)."
            : "Internal SSD SMART status is no longer Verified."
        return AlertEvent(category: .smart, severity: 2,
                          message: message)
    }

    private mutating func evaluateNetwork(_ network: AlertNetworkState,
                                          now: Double) -> AlertEvent? {
        guard let baseline = networkBaseline else {
            networkBaseline = network
            return nil
        }
        if network == baseline {
            networkPending = nil
            networkPendingCount = 0
            return nil
        }
        if network == networkPending {
            networkPendingCount += 1
        } else {
            networkPending = network
            networkPendingCount = 1
        }
        guard networkPendingCount >= Self.networkStableSamples
        else { return nil }
        let previous = baseline
        networkBaseline = network
        networkPending = nil
        networkPendingCount = 0
        let cooldownElapsed = networkLastAlertAt.map {
            now - $0 >= Self.networkCooldownSeconds
        } ?? true
        guard cooldownElapsed else { return nil }
        networkLastAlertAt = now
        return AlertEvent(
            category: .network, severity: 1,
            message: "Network changed: "
                + Self.networkChangeDescription(from: previous,
                                                to: network)
                + ".")
    }

    private static func networkChangeDescription(
        from old: AlertNetworkState,
        to new: AlertNetworkState) -> String {
        var parts: [String] = []
        if old.ethConnected != new.ethConnected {
            parts.append(new.ethConnected
                ? "Ethernet connected" : "Ethernet disconnected")
        } else if new.ethConnected, old.ethIPv4 != new.ethIPv4 {
            parts.append(new.ethIPv4.isEmpty
                ? "Ethernet lost its IPv4 address"
                : "Ethernet IPv4 is now \(new.ethIPv4)")
        }
        if old.wifiConnected != new.wifiConnected {
            parts.append(new.wifiConnected
                ? "Wi-Fi connected" : "Wi-Fi disconnected")
        } else if new.wifiConnected, old.wifiIPv4 != new.wifiIPv4 {
            parts.append(new.wifiIPv4.isEmpty
                ? "Wi-Fi lost its IPv4 address"
                : "Wi-Fi IPv4 is now \(new.wifiIPv4)")
        }
        return parts.isEmpty ? "connection state changed"
            : parts.joined(separator: "; ")
    }
}
