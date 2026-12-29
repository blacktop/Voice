import AVFAudio
import Foundation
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
        var remainingLeftover = MicrophoneGate.leftover
        var hasForwardedAudio = false

        mutating func framesToSkip(in buffer: AVAudioPCMBuffer) -> AVAudioFrameCount {
            guard remainingLeftover > 0 else { return 0 }
            let rate = buffer.format.sampleRate
            let frames = (remainingLeftover * rate).rounded()
            let skip = min(frames, Double(buffer.frameLength))
            remainingLeftover = (frames - skip) / rate
            return AVAudioFrameCount(skip)
        }

        mutating func forward(_ audio: AVAudioPCMBuffer, needsLink: Bool) {
            if onAudio != nil, !needsLink || audio.endsWithSound {
                onAudio?()
                onAudio = nil
            }
            onBuffer(audio)
            hasForwardedAudio = true
        }
    }

    private struct State {
        /// The source whose buffers are passed on.
        var source: Source?
        /// Core Audio can call back before open succeeds, even when it then throws.
        /// Keep owned samples until that call returns. Nil once the source is open.
        var openingBuffers: [AVAudioPCMBuffer]?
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

    /// Only silence that reached the capture can count as a muted microphone.
    var hasForwardedAudio: Bool {
        state.withLock { $0.source?.hasForwardedAudio == true }
    }

    /// Begins holding buffers until the source opens. A stopping capture must not reopen.
    func open(
        attempt: Int, onBuffer: @escaping Microphone.BufferHandler,
        onAudio: @escaping @Sendable () -> Void
    ) -> Bool {
        state.withLock { state in
            guard !state.isStopping else { return false }
            state.source = Source(attempt: attempt, onBuffer: onBuffer, onAudio: onAudio)
            state.openingBuffers = []
            return true
        }
    }

    func hasOpened(needsLink: Bool) {
        state.withLock { state in
            guard let buffers = state.openingBuffers.take() else { return }
            for buffer in buffers { state.source?.forward(buffer, needsLink: needsLink) }
        }
    }

    /// - Parameter needsLink: whether the source delivers audio before the microphone does.
    func deliver(_ buffer: AVAudioPCMBuffer, from attempt: Int, needsLink: Bool) {
        state.withLock { state in
            guard var source = state.source, source.attempt == attempt, buffer.frameLength > 0
            else { return }
            state.lastBuffer = .now
            defer { state.source = source }
            let skip = needsLink ? source.framesToSkip(in: buffer) : 0
            guard skip < buffer.frameLength else { return }
            let audio = buffer.mixedToMono()
            if state.openingBuffers == nil, skip == 0 {
                return source.forward(audio, needsLink: needsLink)
            }
            guard let copy = audio.copyFrames(skipping: skip) else { return }
            if state.openingBuffers != nil {
                state.openingBuffers?.append(copy)
            } else {
                source.forward(copy, needsLink: needsLink)
            }
        }
    }

    /// Called at the moment the user ends the capture, which can be well before the
    /// microphone closes. An open source may still hand over what it has recorded. One that
    /// is opening records only what is said after this, so nothing of it is let through.
    func beginStopping() {
        state.withLock { state in
            state.isStopping = true
            if state.openingBuffers.take() != nil { state.source = nil }
        }
    }

    func finishStopping() { state.withLock { $0.isStopping = false } }

    func close() {
        state.withLock {
            $0.source = nil
            $0.openingBuffers = nil
        }
    }
}

extension AVAudioPCMBuffer {
    /// The device can reuse its memory as soon as the callback returns.
    fileprivate func copyFrames(skipping skip: AVAudioFrameCount) -> sending AVAudioPCMBuffer? {
        let frames = frameLength - skip
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return nil
        }
        copy.frameLength = frames
        let stride = Int(format.streamDescription.pointee.mBytesPerFrame)
        let offset = Int(skip) * stride
        let count = Int(frames) * stride
        let input = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard input.count == output.count else { return nil }
        for index in input.indices {
            let plane = input[index]
            guard let data = plane.mData, offset + count <= Int(plane.mDataByteSize) else {
                return nil
            }
            let destination = output[index]
            guard let target = destination.mData, count <= Int(destination.mDataByteSize) else {
                return nil
            }
            let samples = Data(bytes: data + offset, count: count)
            samples.copyBytes(to: UnsafeMutableRawBufferPointer(start: target, count: count))
        }
        return copy
    }

    /// Whether the last 10 ms of a mono buffer are louder than -100 dB. The noise of live
    /// AirPods is at about -50 dB, and one step of 16-bit audio is at -90 dB.
    fileprivate var endsWithSound: Bool {
        guard let samples = floatChannelData?.pointee else { return true }
        return UnsafeBufferPointer(start: samples, count: Int(frameLength))
            .suffix(Int(format.sampleRate / 100))
            .contains { abs($0) > 0.000_01 }
    }
}
