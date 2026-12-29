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
        /// Called with the first buffer only.
        var onAudio: (@Sendable () -> Void)?
        var isOpening = true
    }

    private struct State {
        /// The source whose buffers are passed on.
        var source: Source?
        var isStopping = false
        var lastBuffer = SuspendingClock.now
    }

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

    func deliver(_ buffer: AVAudioPCMBuffer, from attempt: Int) {
        state.withLock { state in
            guard state.source?.attempt == attempt, buffer.frameLength > 0 else { return }
            state.lastBuffer = .now
            state.source?.onAudio?()
            state.source?.onAudio = nil
            state.source?.onBuffer(buffer.mixedToMono())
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
