import AVFAudio
import Foundation
import Speech
import Synchronization
import VoiceAudio

/// Wraps the macOS 27 `AnalyzerInputConverter`, used instead of the direct
/// `AnalyzerInput(buffer:)` path because that initializer traps inside
/// Speech.framework on macOS 27 (filed with Apple; the initializer itself is
/// not deprecated — only `AnalyzerInput.buffer` is).
/// Swift forbids `@available` on stored properties, so the converter
/// is held as `AnyObject` and cast at each use. The lock serializes the capture
/// thread's `convert` against `flush` on stop, since the converter buffers
/// samples across calls.
///
/// Only the async `AnalyzerInputConverter.converter(compatibleWith:)` factory
/// may be used: the synchronous `init(analyzerFormat:)` never returns on
/// macOS 27 beta 4.
final class AnalyzerInputConversion: @unchecked Sendable {
    private let converter: AnyObject
    private let lock = NSLock()

    @available(macOS 27, *)
    private init(converter: AnalyzerInputConverter) {
        self.converter = converter
    }

    @available(macOS 27, *)
    static func make(compatibleWith modules: [any SpeechModule]) async throws
        -> AnalyzerInputConversion
    {
        AnalyzerInputConversion(
            converter: try await AnalyzerInputConverter.converter(compatibleWith: modules)
        )
    }

    func convert(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime?) throws -> [AnalyzerInput] {
        guard #available(macOS 27, *), let converter = converter as? AnalyzerInputConverter
        else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return try converter.convert(buffer, at: time)
    }

    /// Drains samples the converter is holding for resampling. Without this the
    /// tail of a short utterance never reaches the analyzer.
    func flush() throws -> [AnalyzerInput] {
        guard #available(macOS 27, *), let converter = converter as? AnalyzerInputConverter
        else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return try converter.flush()
    }
}

/// Feeds the microphone to the speech analyzer, for one capture at a time.
final class MicrophoneInput: Sendable {
    private let microphone = Microphone()
    private let feed = Mutex<AnalyzerFeed?>(nil)

    /// Runs on the caller's actor up to the microphone, so a `stop()` that the caller
    /// makes later cannot overtake it.
    ///
    /// - Parameter inputConversion: the macOS 27 converter, built by the caller
    ///   in an async context. When nil, the legacy AVAudioConverter path runs.
    nonisolated(nonsending) func start(
        outputFormat: AVAudioFormat,
        inputConversion: AnalyzerInputConversion?,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws -> AsyncThrowingStream<AnalyzerInput, Error> {
        stop()
        // Unbounded: AnalyzerInput carries no time codes (the analyzer appends
        // each buffer after the last), so dropping the oldest buffers silently
        // splices the audio timeline and corrupts recognition of long speech.
        // Memory is bounded by capture length (~1.4 KB per converted buffer).
        let input = AsyncThrowingStream<AnalyzerInput, Error>.makeStream(
            bufferingPolicy: .unbounded
        )
        let feed = AnalyzerFeed(
            continuation: input.continuation,
            outputFormat: outputFormat,
            inputConversion: inputConversion,
            onFailure: onFailure
        )
        self.feed.withLock { $0 = feed }
        try await microphone.start(
            onBuffer: { feed.append($0) },
            onFailure: { feed.fail($0) })
        return input.stream
    }

    func stop() {
        // The microphone first: the feed may only finish after its last buffer.
        microphone.stop()
        feed.withLock { $0.take() }?.finish()
    }
}

/// Converts the audio of one capture and streams it to the analyzer.
///
/// It has no lock: `Microphone` never overlaps its handlers, and calls none once its
/// `stop()` has returned, which is when `finish()` runs.
final class AnalyzerFeed: @unchecked Sendable {
    private let continuation: AsyncThrowingStream<AnalyzerInput, Error>.Continuation
    private let inputConversion: AnalyzerInputConversion?
    private let legacyConverter: CaptureConverter
    private let onFailure: @Sendable (Error) -> Void
    private var hasEnded = false

    init(
        continuation: AsyncThrowingStream<AnalyzerInput, Error>.Continuation,
        outputFormat: AVAudioFormat,
        inputConversion: AnalyzerInputConversion?,
        onFailure: @escaping @Sendable (Error) -> Void
    ) {
        self.continuation = continuation
        self.inputConversion = inputConversion
        legacyConverter = CaptureConverter(to: outputFormat)
        self.onFailure = onFailure
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard !hasEnded else { return }
        do {
            let inputs =
                if let inputConversion {
                    try inputConversion.convert(buffer, at: nil)
                } else {
                    try legacyConverter.convert(buffer).map(Self.makeAnalyzerInput)
                }
            for input in inputs { continuation.yield(input) }
        } catch {
            fail(error)
        }
    }

    func fail(_ error: Error) {
        guard !hasEnded else { return }
        hasEnded = true
        continuation.finish(throwing: error)
        onFailure(error)
    }

    /// Drains the converter first: its tail must reach the analyzer before the stream
    /// finishes, or the end of a short utterance is lost.
    func finish() {
        guard !hasEnded else { return }
        hasEnded = true
        Self.finishInputStream(continuation) {
            if let inputConversion { return try inputConversion.flush() }
            return try legacyConverter.finish().map(Self.makeAnalyzerInput)
        }
    }

    static func finishInputStream(
        _ continuation: AsyncThrowingStream<AnalyzerInput, Error>.Continuation,
        flushing flush: () throws -> [AnalyzerInput]
    ) {
        do {
            for input in try flush() {
                continuation.yield(input)
            }
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    /// Converted live buffers are contiguous in converter-output order. Leaving
    /// the time code nil tells SpeechAnalyzer to append each one after the prior
    /// buffer instead of reusing a source-clock timestamp that conversion
    /// rounding or priming may make overlap the converted audio.
    static func makeAnalyzerInput(buffer: AVAudioPCMBuffer) -> AnalyzerInput {
        AnalyzerInput(buffer: buffer)
    }
}
