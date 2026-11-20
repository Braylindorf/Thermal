import Foundation
import ServiceManagement
import FanControlCore

public enum LoginItemState: Equatable, Sendable {
    case enabled
    case disabled
    /// Registered, but the user has to allow it in System Settings › General › Login Items.
    case needsApproval
    /// Launch at login can't be used here (demo, or not running from the .app bundle).
    case unavailable(reason: String)

    public var isOn: Bool { self == .enabled || self == .needsApproval }
}

/// Launch at login, behind a protocol so the model is testable without registering anything.
@MainActor
public protocol LoginItemControlling: AnyObject {
    func currentState() -> LoginItemState
    func setEnabled(_ enabled: Bool) throws
    func openSystemSettings()
}

/// The real thing: `SMAppService.mainApp`. Only offered when running as the bundled app.
@MainActor
public final class SystemLoginItem: LoginItemControlling {
    public init() {}

    private var unavailableReason: String? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app" else {
            return "Available when Mac Fan Control runs from its app bundle."
        }
        guard bundle.bundleIdentifier == FanControlIdentifiers.appBundleID else {
            return "Available only in the installed Mac Fan Control app."
        }
        return nil
    }

    public func currentState() -> LoginItemState {
        if let reason = unavailableReason { return .unavailable(reason: reason) }
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .needsApproval
        case .notRegistered, .notFound: return .disabled
        @unknown default: return .disabled
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        guard unavailableReason == nil else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    public func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Used by the demo: never touches the system.
@MainActor
public final class UnavailableLoginItem: LoginItemControlling {
    let reason: String
    public init(reason: String) { self.reason = reason }
    public func currentState() -> LoginItemState { .unavailable(reason: reason) }
    public func setEnabled(_ enabled: Bool) throws {}
    public func openSystemSettings() {}
}
