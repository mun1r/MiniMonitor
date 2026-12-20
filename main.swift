import AppKit

// Single-instance guard: avoid duplicate menu bar icons if launched twice.
if let bundleID = Bundle.main.bundleIdentifier {
    let myPID = ProcessInfo.processInfo.processIdentifier
    let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .contains { $0.processIdentifier != myPID }
    if alreadyRunning {
        exit(0)
    }
}

// Entry point. Top-level code in main.swift; the delegate is kept alive by
// this global for the lifetime of the process (NSApplication.delegate is weak).
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
