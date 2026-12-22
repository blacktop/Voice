import Foundation
import Observation
import ServiceManagement

/// The system calls behind `LaunchAtLogin`, replaceable so tests need not
/// change the real login items of the machine running them.
@MainActor
protocol LoginItemServing {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemServing {}

/// Whether macOS opens Voice when the user logs in.
///
/// macOS owns this setting, and the user can change it in System Settings
/// without Voice running, so the state is read back from the system after
/// every change and on `refresh()`, never cached as a preference.
@MainActor
@Observable
public final class LaunchAtLogin {
    public enum State: Equatable {
        case off
        case on
        /// Registered, but macOS will not open Voice until the user allows it
        /// in System Settings › General › Login Items & Extensions.
        case needsApproval
    }

    public private(set) var state: State = .off
    /// Why the last change failed, until a later one succeeds or the system
    /// state moves on, such as when the user approves Voice in System Settings.
    public private(set) var errorMessage: String?

    private let service: any LoginItemServing

    public convenience init() {
        self.init(service: SMAppService.mainApp)
    }

    init(service: any LoginItemServing) {
        self.service = service
        refresh()
    }

    /// Whether Voice is registered, even if the user has yet to approve it.
    /// Setting it changes the system's login items; a failure is reported in
    /// `errorMessage` and leaves the value as the system has it.
    public var isEnabled: Bool {
        get { state != .off }
        set { setEnabled(newValue) }
    }

    public func refresh() {
        let current = Self.state(for: service.status)
        guard current != state else { return }
        state = current
        errorMessage = nil
    }

    public func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func setEnabled(_ enabled: Bool) {
        // Registering twice or unregistering an absent item is an error, and
        // the system may have changed since the last refresh.
        refresh()
        do {
            if enabled, !isEnabled {
                try service.register()
            } else if !enabled, isEnabled {
                try service.unregister()
            }
            errorMessage = nil
        } catch {
            errorMessage =
                "Could not turn \(enabled ? "on" : "off") “Open Voice at login”: "
                + error.localizedDescription
        }
        refresh()
    }

    private static func state(for status: SMAppService.Status) -> State {
        switch status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        case .notRegistered, .notFound: .off
        @unknown default: .off
        }
    }
}
