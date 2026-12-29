import AVFAudio
import Foundation

/// The hardware side of `Microphone`, opened once.
protocol MicrophoneSource: AnyObject {
    var isRunning: Bool { get }
    /// Whether it delivers audio before its microphone is connected.
    var needsLink: Bool { get }

    /// `onChange` reports that the hardware changed, on any thread. The source may have
    /// stopped by then.
    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onChange: @escaping @Sendable () -> Void
    ) throws
    func close()
}

struct NoInputError: LocalizedError {
    let errorDescription: String? = "The input device offers no audio."
}

extension MicrophoneSource {
    /// Without permission, macOS delivers silence and no error.
    func checkPermission() throws {
        guard AVAudioApplication.shared.recordPermission != .denied else {
            throw MicrophoneError.notAllowed
        }
    }
}

/// Records from the default input. Has an engine only from `open` to `close`. An engine keeps
/// AirPods in headset mode while it exists, and destroying it ends that mode at once, also for
/// an engine made after it.
final class AudioEngineSource: MicrophoneSource {
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var hasTap = false

    var isRunning: Bool { engine?.isRunning == true }

    var needsLink: Bool { DefaultAudioInput.current()?.isBluetooth == true }

    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onChange: @escaping @Sendable () -> Void
    ) throws {
        try checkPermission()
        let engine = AVAudioEngine()
        // Without an input device, using the input raises an exception, which ends the app.
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw NoInputError() }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in onChange() }
        do {
            try installTap(on: engine.inputNode, onBuffer)
            hasTap = true
            try engine.start()
        } catch {
            close()
            throw error
        }
    }

    /// Leaves the format to the engine. Naming one raises an exception when the hardware
    /// has changed since it was read.
    private func installTap(
        on input: AVAudioInputNode, _ onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        // A request for the smallest buffers. The documented range starts at 100 ms.
        let bufferSize: AVAudioFrameCount = 1_024
        if #available(macOS 27, *) {
            try input.installAudioTap(
                onBus: 0, bufferSize: bufferSize, format: nil
            ) { buffer, _ in onBuffer(AVAudioPCMBuffer(copying: buffer)) }
        } else {
            input.installTap(
                onBus: 0, bufferSize: bufferSize, format: nil
            ) { buffer, _ in onBuffer(buffer) }
        }
    }

    func close() {
        guard let engine = engine.take() else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if engine.isRunning { engine.stop() }
        if hasTap { engine.inputNode.removeTap(onBus: 0) }
        hasTap = false
    }

    deinit { close() }
}
