import SwiftUI
import VoicePlatform

struct GeneralSettingsPage: View {
    @Bindable var model: VoiceAppModel

    /// What the user still has to allow, or nil when Voice may control every app.
    private var accessibilityHint: String? {
        switch model.accessibilityAccess {
        case .allApps:
            nil
        case .chosenApps:
            "Voice can type only into the apps you have allowed. To add another, open "
                + "Voice's entry in System & App Protection Override."
        case .denied:
            "Voice cannot type into any app until you allow it in System Settings."
        }
    }

    var body: some View {
        VStack(spacing: VoiceVisualStyle.sectionSpacing) {
            VoiceSectionCard(
                "Permissions",
                detail: "Voice needs all three permissions for capture and target-safe insertion.",
                systemImage: "checkmark.shield"
            ) {
                VStack(spacing: 10) {
                    PermissionStatusRow(
                        title: "Microphone",
                        granted: model.microphoneGranted
                    )
                    PermissionStatusRow(
                        title: "Accessibility",
                        granted: model.accessibilityAccess != .denied,
                        grantedLabel: model.accessibilityAccess == .chosenApps
                            ? "Chosen apps only" : "Granted"
                    )
                    PermissionStatusRow(
                        title: "Input Monitoring",
                        granted: model.inputMonitoringGranted
                    )
                }

                if let accessibilityHint {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Button(
                            "Open Accessibility Settings",
                            action: VoicePermissions.openAccessibilitySettings)
                        VoiceSupportingText(accessibilityHint)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Button("Request or Refresh", action: model.requestPermissions)
                        .buttonStyle(.glassProminent)
                    VoiceSupportingText(
                        "After changing Privacy & Security settings, return to Voice. "
                            + "If the event tap remains unavailable, quit and reopen the app."
                    )
                }

                Divider()

                LabeledContent("System audio input") {
                    Text(model.defaultAudioInputDetail)
                        .foregroundStyle(
                            model.recordsWithBluetoothMicrophone ? .orange : .secondary
                        )
                }
                if model.recordsWithBluetoothMicrophone {
                    Label(
                        "Bluetooth microphone audio can take longer to become ready or change "
                            + "quality when the headset switches profiles. Voice waits for real "
                            + "audio before it shows Listening and plays a short sound; "
                            + "start speaking then. Choose another input in System "
                            + "Settings if capture remains unreliable.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                Toggle(
                    "Use the Mac's microphone instead of a Bluetooth one",
                    isOn: $model.prefersBuiltInMicrophone
                )
                VoiceSupportingText(
                    "On by default. With headphones such as AirPods, you can speak at once "
                        + "and music keeps playing normally. Voice still uses the Bluetooth "
                        + "microphone when the Mac's lid is closed or it has no microphone. "
                        + "Otherwise Voice follows the macOS default input, and it never "
                        + "changes that setting."
                )
            }

            VoiceSectionCard(
                "Capture and insertion",
                detail: "One global hold gesture, with a compatibility insertion path.",
                systemImage: "keyboard"
            ) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                    GridRow {
                        Text("Hotkeys")
                            .foregroundStyle(.secondary)
                        Text("Right Option · Shift then Right Option")
                    }
                    GridRow {
                        Text("Event tap")
                            .foregroundStyle(.secondary)
                        Text(model.eventTapDescription)
                            .foregroundStyle(model.isHotkeyAvailable ? .green : .red)
                    }
                    GridRow {
                        Text("Last hotkey")
                            .foregroundStyle(.secondary)
                        Text(model.hotkeyDetectionDescription)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VoiceSupportingText(
                    "Hold the Option key immediately to the right of the space bar until "
                        + "the overlay says Listening. Left Option is intentionally ignored. "
                        + "On first use, model preparation may ask you to hold the key again."
                )

                Divider()

                Toggle(
                    "Compatibility insertion for terminals and other apps",
                    isOn: $model.compatibilityInsertionEnabled
                )
                VoiceSupportingText(
                    "On by default. ChatGPT uses its native Paste command. "
                        + "Other apps try direct Accessibility insertion first; "
                        + "Rex, Safari, and Brave can fall back to a temporary local clipboard paste. "
                        + "Voice restores the previous clipboard unless you copy something else. "
                        + "Other apps use targeted Unicode events. Voice stops if focus changes "
                        + "and never pastes through the clipboard into a detected password field."
                )
            }

            VoiceSectionCard(
                "History",
                detail: "Local, encrypted, and disabled until you opt in.",
                systemImage: "lock.doc"
            ) {
                Toggle("Encrypted local history", isOn: $model.historyEnabled)
                VoiceSupportingText(
                    "Raw microphone audio is never retained. Session export is always explicit."
                )
            }

            VoiceSectionCard(
                "Startup",
                detail: "Have Voice in the menu bar as soon as you log in.",
                systemImage: "power"
            ) {
                LaunchAtLoginControls(launchAtLogin: model.launchAtLogin)
            }
        }
    }
}

private struct LaunchAtLoginControls: View {
    @Bindable var launchAtLogin: LaunchAtLogin

    var body: some View {
        Toggle("Open Voice at login", isOn: $launchAtLogin.isEnabled)

        if launchAtLogin.state == .needsApproval {
            Label(
                "macOS will not open Voice at login until you allow it in Login Items.",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            Button("Open Login Items Settings", action: launchAtLogin.openSystemSettings)
        }

        if let error = launchAtLogin.errorMessage {
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
        }

        VoiceSupportingText(
            "Off by default. This is the same setting as Voice's entry in System Settings "
                + "› General › Login Items & Extensions."
        )
    }
}

private struct PermissionStatusRow: View {
    let title: String
    let granted: Bool
    var grantedLabel = "Granted"

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Label(
                granted ? grantedLabel : "Required",
                systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
            )
            .foregroundStyle(granted ? .green : .orange)
        }
        .accessibilityElement(children: .combine)
    }
}
