import Foundation
import ServiceManagement

enum OpenAtLogin {
    enum State: Equatable {
        case off, on, needsApproval, unavailable
    }

    static var state: State {
        switch SMAppService.mainApp.status {
        case .notRegistered: return .off
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        case .notFound:
            // A signed but as-yet unknown main app can have no service record.
            // Let the user request registration and surface any error from macOS.
            return Bundle.main.bundleURL.pathExtension == "app" ? .off : .unavailable
        @unknown default: return .unavailable
        }
    }

    static func removeRegistration() throws {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval:
            try SMAppService.mainApp.unregister()
        case .notRegistered, .notFound: break
        @unknown default: throw Failure("Cannot determine Open at Login status.")
        }
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)
        UserDefaults.standard.synchronize()
    }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    /// Call only when the user selects the login item in the menu.
    static func toggle() throws {
        switch state {
        case .off:
            try SMAppService.mainApp.register()
        case .on, .needsApproval:
            try SMAppService.mainApp.unregister()
        case .unavailable:
            break
        }
    }
}
