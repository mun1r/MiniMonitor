import Foundation
import ServiceManagement

// MARK: - Launch at login
//
// SMAppService is the supported way for an app to register itself as a
// login item; it shows up in System Settings > General > Login Items &
// Extensions, where the user can also turn it off. (The macOS 12
// LaunchAgent fallback was removed when the deployment target moved to
// macOS 15 for the Mac mini M4.)

enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// True when registration succeeded but the user still has to approve
    /// it in System Settings.
    static var needsApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
