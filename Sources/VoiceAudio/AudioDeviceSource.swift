import AVFAudio
import CoreAudio
import os

/// Records from one device, whatever the default input is.
///
/// An `AVAudioEngine` cannot do that. It opens the default input before it can be given
/// another device, and that alone puts AirPods in headset mode.
final class AudioDeviceSource: MicrophoneSource {
    private static let logger = Logger(subsystem: "io.blacktop.Voice", category: "microphone")

    private let device: AudioDeviceID
    private let queue = DispatchQueue(
        label: "io.blacktop.Voice.microphone.device", qos: .userInteractive)
    private var format: AVAudioFormat?
    private var recorder: AudioDeviceIOProcID?
    private var formatListener: (stream: AudioStreamID, block: AudioObjectPropertyListenerBlock)?

    init(device: AudioDeviceID) { self.device = device }

    let needsLink = false

    /// A device goes on after another app changes its format, with audio that no longer
    /// fits `format`.
    var isRunning: Bool { recorder != nil && format == stream.flatMap(Self.format(of:)) }

    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onChange: @escaping @Sendable () -> Void
    ) throws {
        try checkPermission()
        guard let stream, let format = Self.format(of: stream) else { throw NoInputError() }
        self.format = format
        do {
            try check(
                AudioDeviceCreateIOProcIDWithBlock(&recorder, device, queue) { _, input, _, _, _ in
                    // The memory of `input` is only valid during this call.
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input)
                    else { return }
                    if #available(macOS 27, *) {
                        onBuffer(AVAudioPCMBuffer(copying: buffer))
                    } else {
                        onBuffer(buffer)
                    }
                })
            let listener: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
            var address = AudioProperty.address(kAudioStreamPropertyVirtualFormat)
            try check(AudioObjectAddPropertyListenerBlock(stream, &address, queue, listener))
            formatListener = (stream, listener)
            try check(AudioDeviceStart(device, recorder))
        } catch {
            close()
            throw error
        }
        Self.logger.notice("recording with the Mac's own microphone")
    }

    func close() {
        if let (stream, listener) = formatListener.take() {
            var address = AudioProperty.address(kAudioStreamPropertyVirtualFormat)
            AudioObjectRemovePropertyListenerBlock(stream, &address, queue, listener)
        }
        guard let recorder = recorder.take() else { return }
        AudioDeviceStop(device, recorder)
        AudioDeviceDestroyIOProcID(device, recorder)
    }

    deinit { close() }

    private var stream: AudioStreamID? {
        AudioProperty.value(
            of: kAudioDevicePropertyStreams, in: device, scope: kAudioObjectPropertyScopeInput,
            AudioStreamID(kAudioObjectUnknown))
    }

    private static func format(of stream: AudioStreamID) -> AVAudioFormat? {
        guard
            var description = AudioProperty.value(
                of: kAudioStreamPropertyVirtualFormat, in: stream, AudioStreamBasicDescription()),
            description.mSampleRate > 0
        else { return nil }
        return AVAudioFormat(streamDescription: &description)
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
