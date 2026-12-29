import AVFAudio
import Foundation
import Synchronization
import VoiceAudio
import os

struct MLXCapturedAudio: Sendable {
    let samples: [Float]
    let sampleRate: Double

    var duration: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(samples.count) / sampleRate
    }
}

protocol MLXAudioCapturing: Sendable {
    /// Runs on the caller's actor up to the microphone, so a `stop()` or `cancel()` that the
    /// caller makes later cannot overtake it.
    nonisolated(nonsending) func start(
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws
    func stop() throws -> MLXCapturedAudio
    func cancel()
}

/// Captures raw microphone buffers only in memory and converts them to the
/// 16 kHz mono Float32 representation expected by the selected ASR model.
final class MLXAudioCapture: MLXAudioCapturing {
    private let microphone: Microphone
    private let recording = Mutex<MLXAudioRecording?>(nil)

    init(prefersBuiltInMicrophone: @escaping @Sendable () -> Bool) {
        microphone = Microphone(prefersBuiltIn: prefersBuiltInMicrophone)
    }

    nonisolated(nonsending) func start(
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws {
        let recording = try MLXAudioRecording(onFailure: onFailure)
        self.recording.withLock { $0 = recording }
        try await microphone.start(
            onBuffer: { recording.append($0) },
            onFailure: { recording.fail($0) })
    }

    func stop() throws -> MLXCapturedAudio {
        microphone.stop()
        guard let recording = recording.withLock({ $0.take() }) else {
            throw MLXSpeechRecognizerError.notRunning
        }
        return try recording.audio()
    }

    func cancel() {
        microphone.stop()
        recording.withLock { $0 = nil }
    }
}

/// What one capture has heard so far.
///
/// It has no lock: `Microphone` never overlaps its handlers, and calls none once its
/// `stop()` has returned, which is when `audio()` is read.
final class MLXAudioRecording: @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.blacktop.Voice", category: "microphone")

    private let maximumDuration: TimeInterval
    private let sampleRate: Double
    private let onFailure: @Sendable (Error) -> Void
    private let converter: CaptureConverter
    private var samples: [Float] = []
    private var failure: Error?

    init(
        maximumDuration: TimeInterval = 600,
        onFailure: @escaping @Sendable (Error) -> Void
    ) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
        else {
            throw MLXSpeechRecognizerError.invalidAudioFormat
        }
        converter = CaptureConverter(to: format)
        sampleRate = format.sampleRate
        self.maximumDuration = maximumDuration
        self.onFailure = onFailure
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard failure == nil else { return }
        do {
            guard try keep(converter.convert(buffer)) else {
                throw MLXSpeechRecognizerError.audioDurationLimit(maximumDuration)
            }
        } catch {
            fail(error)
        }
    }

    func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        onFailure(error)
    }

    /// A capture that ended early still returns what it heard. Only one that
    /// heard nothing reports why it ended.
    func audio() throws -> MLXCapturedAudio {
        do {
            _ = try keep(converter.finish())
        } catch {
            Self.logger.error(
                "the end of a recording was lost: \(error.localizedDescription, privacy: .public)")
            failure = failure ?? error
        }
        if let failure, samples.isEmpty { throw failure }
        return MLXCapturedAudio(samples: samples, sampleRate: sampleRate)
    }

    /// Returns false when the time limit cuts some of it off.
    private func keep(_ buffers: [AVAudioPCMBuffer]) throws -> Bool {
        let heard = try buffers.flatMap(Self.monoSamples(from:))
        let room = Int(maximumDuration * sampleRate) - samples.count
        samples.append(contentsOf: heard.prefix(room))
        return heard.count <= room
    }

    static func monoSamples(from buffer: AVAudioPCMBuffer) throws -> [Float] {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
            buffer.format.channelCount == 1,
            let channel = buffer.floatChannelData?.pointee
        else {
            throw MLXSpeechRecognizerError.invalidAudioFormat
        }
        return Array(
            UnsafeBufferPointer(
                start: channel,
                count: Int(buffer.frameLength)
            )
        )
    }
}
