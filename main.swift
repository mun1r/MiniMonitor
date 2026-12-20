import AppKit

// Entry point. Top-level code in main.swift; the delegate is kept alive by
// this global for the lifetime of the process (NSApplication.delegate is weak).
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
