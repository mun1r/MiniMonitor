import AppKit
import Darwin

// Race-free single-instance guard via kernel flock(). If another instance
// already holds the lock, activate it and exit cleanly.
let lockPath = (NSTemporaryDirectory() as NSString)
    .appendingPathComponent("com.local.MiniMonitor.\(getuid()).lock")
let instanceLockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
let lockHeldByOther = instanceLockFD >= 0
    && flock(instanceLockFD, LOCK_EX | LOCK_NB) != 0
    && errno == EWOULDBLOCK
// If the lock file cannot be opened at all, fall back to checking for a
// running instance instead of running unguarded.
let fallbackDuplicate = instanceLockFD < 0
    && Bundle.main.bundleIdentifier.map { bundleID in
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    } == true
if lockHeldByOther || fallbackDuplicate {
    if instanceLockFD >= 0 { close(instanceLockFD) }
    if let bundleID = Bundle.main.bundleIdentifier {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let existing = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != myPID }) {
            existing.activate()
        }
    }
    exit(0)
}

// Entry point. Top-level code in main.swift; the delegate and instanceLockFD
// stay alive for the lifetime of the process (NSApplication.delegate is weak).
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
