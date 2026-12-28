import Foundation
import ServiceManagement
import SessionIPC

enum LaunchAtLoginManager {
    static func currentState() -> HostLaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered, .notFound:
            return .disabled
        @unknown default:
            return .disabled
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) throws -> HostLaunchAtLoginStatus {
        if enabled {
            if currentState() == .enabled {
                return .enabled
            }
            try SMAppService.mainApp.register()
            return currentState()
        } else {
            if currentState() == .disabled {
                return .disabled
            }
            try SMAppService.mainApp.unregister()
            return currentState()
        }
    }

    @discardableResult
    static func toggle() throws -> HostLaunchAtLoginStatus {
        switch currentState() {
        case .enabled:
            return try setEnabled(false)
        case .disabled:
            return try setEnabled(true)
        case .requiresApproval:
            openSystemSettings()
            return .requiresApproval
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
