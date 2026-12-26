import Foundation

/// Owns at most one idle-sleep activity. Main-thread only; never persisted.
final class KeepAwake {
    private let begin: () -> any NSObjectProtocol
    private let end: (any NSObjectProtocol) -> Void
    private var activity: (any NSObjectProtocol)?

    var isEnabled: Bool { activity != nil }

    // The injected operations let unit tests exercise the lifecycle without
    // actually preventing the test Mac from sleeping.
    init(begin: @escaping () -> any NSObjectProtocol,
         end: @escaping (any NSObjectProtocol) -> Void) {
        self.begin = begin
        self.end = end
    }

    #if os(macOS)
    convenience init() {
        self.init(begin: {
            // Only idle system sleep: no display-sleep assertion or request
            // for elevated execution priority. Manual sleep remains possible.
            ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled,
                reason: "MiniMonitor Keep Awake")
        }, end: { activity in
            ProcessInfo.processInfo.endActivity(activity)
        })
    }
    #endif

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard activity == nil else { return }
            activity = begin()
        } else if let current = activity {
            activity = nil
            end(current)
        }
    }

    func toggle() {
        setEnabled(!isEnabled)
    }

    deinit {
        setEnabled(false)
    }
}
