import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// The apps Voice may control. Since macOS 27.3 the user can allow single apps
/// instead of all of them.
public enum AccessibilityAccess: Sendable {
    case denied
    case chosenApps
    case allApps
}

public enum VoicePermissions {
    public static var hasMicrophoneAccess: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            true
        case .notDetermined:
            await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            false
        @unknown default:
            false
        }
    }

    public static var accessibilityAccess: AccessibilityAccess {
        guard hasAccessibilityAccess(prompt: false) else { return .denied }
        if #available(macOS 27.3, *),
            !hasAccessibilityAccess(to: kAXTrustedCheckTargetAllApplications, prompt: false)
        {
            return .chosenApps
        }
        return .allApps
    }

    /// Whether macOS lets Voice control at least one app, which since macOS 27.3
    /// says nothing about any particular app.
    public static func hasAccessibilityAccess(prompt: Bool) -> Bool {
        // The exported C global is annotated as mutable and therefore rejected
        // by Swift 6 strict concurrency. Its documented CFString value is stable.
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Whether macOS lets Voice control the app with this bundle identifier.
    ///
    /// With `prompt`, developers report that macOS 27.3 asks the user only if the
    /// app is already on Voice's list as Ask First and shows nothing for any
    /// other, so callers must explain the problem themselves.
    @available(macOS 27.3, *)
    static func hasAccessibilityAccess(to bundleIdentifier: CFString, prompt: Bool) -> Bool {
        let options =
            [
                "AXTrustedCheckOptionPrompt" as CFString: prompt as CFBoolean,
                kAXTrustedCheckOptionTargetBundleIdentifier: bundleIdentifier,
            ] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Opens the page that lists the apps Voice may control. macOS 27.3 renamed
    /// it to System & App Protection Override but kept the address.
    @MainActor
    public static func openAccessibilitySettings() {
        let address =
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
            + "?Privacy_Accessibility"
        guard let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }

    public static var hasInputMonitoringAccess: Bool {
        CGPreflightListenEventAccess()
    }

    public static func requestInputMonitoringAccess() -> Bool {
        if CGPreflightListenEventAccess() {
            return true
        }
        return CGRequestListenEventAccess()
    }
}
