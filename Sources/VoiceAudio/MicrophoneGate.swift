import AVFAudio
import Synchronization

/// Decides which buffers reach a capture.
///
/// One lock covers every source and is held while a buffer is handled. So handlers never
/// overlap, not even when one source replaces another, and none runs once `close()` has
/// returned.
final class MicrophoneGate: Sendable {
    private struct Source {
        let attempt: Int
        let onBuffer: Microphone.BufferHandler
        /// Called once, when the microphone hears something.
        var onAudio: (@Sendable () -> Void)?
        var isOpening = true
        /// How many seconds of audio it has delivered.
        var delivered = 0.0
    }

    private struct State {
        /// The source whose buffers are passed on.
        var source: Source?
        var isStopping = false
        var lastBuffer = SuspendingClock.now
    }

    /// AirPods start with up to 50 ms left over from the dictation before. It fades by about
    /// 12 dB every 10 ms, and silence follows until the link is up. In five dictations on
    /// 2026-12-29 the leftover was below -150 dB after this many seconds.
    private static let leftover = 0.15

    private let state = Mutex(State())

    /// When audio last arrived.
    var lastBuffer: SuspendingClock.Instant { state.withLock { $0.lastBuffer } }

    /// Lets the buffers of a source through that is about to open. Returns false when the
    /// capture is stopping, in which case the source must not open.
    func open(
        attempt: Int, onBuffer: @escaping Microphone.BufferHandler,
        onAudio: @escaping @Sendable () -> Void
    ) -> Bool {
        state.withLock { state in
            guard !state.isStopping else { return false }
            state.source = Source(attempt: attempt, onBuffer: onBuffer, onAudio: onAudio)
            return true
        }
    }

    func hasOpened() { state.withLock { $0.source?.isOpening = false } }

    /// - Parameter needsLink: whether the source delivers audio before the microphone does.
    func deliver(_ buffer: AVAudioPCMBuffer, from attempt: Int, needsLink: Bool) {
        state.withLock { state in
            guard var source = state.source, source.attempt == attempt, buffer.frameLength > 0
            else { return }
            let audio = buffer.mixedToMono()
            state.lastBuffer = .now
            source.delivered += Double(audio.frameLength) / audio.format.sampleRate
            if !needsLink || source.delivered > Self.leftover && audio.endsWithSound {
                source.onAudio?()
                source.onAudio = nil
            }
            state.source = source
            source.onBuffer(audio)
        }
    }

    /// Called at the moment the user ends the capture, which can be well before the
    /// microphone closes. An open source may still hand over what it has recorded. One that
    /// is opening records only what is said after this, so nothing of it is let through.
    func beginStopping() {
        state.withLock { state in
            state.isStopping = true
            if state.source?.isOpening == true { state.source = nil }
        }
    }

    func finishStopping() { state.withLock { $0.isStopping = false } }

    func close() { state.withLock { $0.source = nil } }
}

extension AVAudioPCMBuffer {
    /// Whether the last 10 ms of a mono buffer are louder than -100 dB. The noise of live
    /// AirPods is at about -50 dB, and one step of 16-bit audio is at -90 dB.
    fileprivate var endsWithSound: Bool {
        guard let samples = floatChannelData?.pointee else { return true }
        return UnsafeBufferPointer(start: samples, count: Int(frameLength))
            .suffix(Int(format.sampleRate / 100))
            .contains { abs($0) > 0.000_01 }
    }

    /// The average of all channels. `AVAudioConverter` cannot do this for more than two:
    /// it turns the inputs of an audio interface into silence.
    public func mixedToMono() -> AVAudioPCMBuffer {
        guard format.channelCount > 1, let input = floatChannelData,
            let mono = AVAudioFormat(
                standardFormatWithSampleRate: format.sampleRate, channels: 1),
            let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: frameLength),
            let output = buffer.floatChannelData?.pointee
        else { return self }
        buffer.frameLength = frameLength
        let channels = Int(format.channelCount)
        for frame in 0..<Int(frameLength) {
            var sum: Float = 0
            for channel in 0..<channels { sum += input[channel][frame * stride] }
            output[frame] = sum / Float(channels)
        }
        return buffer
    }
}
