import CoreAudio
import Foundation

public struct DefaultAudioInputDescription: Equatable, Sendable {
    public let name: String
    public let isBluetooth: Bool

    public init(name: String, isBluetooth: Bool) {
        self.name = name
        self.isBluetooth = isBluetooth
    }
}

/// Read-only reporting for the system-selected input. Voice deliberately does
/// not switch the default device.
public enum DefaultAudioInput {
    public static func current() -> DefaultAudioInputDescription? {
        guard
            let device = AudioProperty.value(
                of: kAudioHardwarePropertyDefaultInputDevice,
                in: AudioObjectID(kAudioObjectSystemObject), AudioDeviceID(kAudioObjectUnknown)),
            device != kAudioObjectUnknown
        else { return nil }
        // kAudioObjectPropertyName is returned +1: "The caller is responsible
        // for releasing the returned CFObject" (AudioHardware.h).
        let name = AudioProperty.value(
            of: kAudioObjectPropertyName, in: device, nil as Unmanaged<CFString>?)
        let transport = AudioProperty.value(
            of: kAudioDevicePropertyTransportType, in: device, UInt32(0))
        return DefaultAudioInputDescription(
            name: name.flatMap { $0?.takeRetainedValue() as String? } ?? "System default input",
            isBluetooth: transport.map(isBluetoothTransport) ?? false
        )
    }

    static func isBluetoothTransport(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Reports every system default-input change for the life of the process.
    /// Without this the reported device only refreshes when Voice is
    /// reactivated, so unplugging a headset while Settings is open leaves a
    /// stale device name and a stale Bluetooth warning on screen.
    public static func observeChanges(_ onChange: @escaping @Sendable () -> Void) {
        var address = AudioProperty.address(kAudioHardwarePropertyDefaultInputDevice)
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main
        ) { _, _ in
            onChange()
        }
    }
}
