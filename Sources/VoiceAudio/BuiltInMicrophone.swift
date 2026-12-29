import CoreAudio
import IOKit
import IOKit.pwr_mgt

/// The Mac's own microphone. It is ready in about 0.06 s, where AirPods take 0.6 s or more
/// and stop playing music normally while they record.
public enum BuiltInMicrophone {
    /// The device to record with in place of the default input. Nil when that is not a
    /// Bluetooth microphone, or when the Mac has no microphone that can hear.
    public static func standIn() -> AudioDeviceID? {
        standIn(for: DefaultAudioInput.current(), isLidClosed: isLidClosed, device: device)
    }

    static func standIn(
        for input: DefaultAudioInputDescription?, isLidClosed: Bool, device: AudioDeviceID?
    ) -> AudioDeviceID? {
        input?.isBluetooth == true && !isLidClosed ? device : nil
    }

    /// Core Audio reports success and no device on a Mac without a microphone.
    private static var device: AudioDeviceID? {
        var address = AudioProperty.address(kAudioHardwarePropertyTranslateUIDToDevice)
        let name = "BuiltInMicrophoneDevice" as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withExtendedLifetime(name) {
            var uid = Unmanaged.passUnretained(name)
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), &uid, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    /// A closed lid disconnects the microphone of a laptop, which then delivers silence.
    /// Other Macs do not have this property.
    private static var isLidClosed: Bool {
        let power = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard power != 0 else { return false }
        defer { IOObjectRelease(power) }
        let state = IORegistryEntryCreateCFProperty(
            power, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)
        return state?.takeRetainedValue() as? Bool == true
    }
}
