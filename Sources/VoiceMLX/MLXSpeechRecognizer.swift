import Foundation
import VoiceCore

public actor MLXSpeechRecognizer: SpeechRecognizing {
    public typealias PreparationHandler = @Sendable (MLXModelPreparationStage) -> Void
    public typealias MetricsHandler = @Sendable (MLXTranscriptionMetrics) -> Void

    /// Voice's directory in Application Support. Shared state that is not a
    /// model — the speech lock, for instance — belongs here rather than inside
    /// the model store.
    public nonisolated static var containerURL: URL {
        let fallback = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let candidates = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )
        let base = candidates.first ?? fallback
        return base.appendingPathComponent("io.blacktop.Voice", isDirectory: true)
    }

    public nonisolated static var modelStoreURL: URL {
        containerURL.appendingPathComponent("MLXModels", isDirectory: true)
    }

    private let model: MLXSpeechModel
    private let capture: any MLXAudioCapturing
    private let decoder: any MLXSpeechDecoding
    private let onMetrics: MetricsHandler
    private let shouldSkipSilentShortAudio: @Sendable () -> Bool
    private var contextualStrings: [String] = []
    private var isPrepared = false
    private var isCapturing = false
    /// Set once `start()` has handed out its stream.
    private var hasStarted = false
    /// The capture failed after it started and was transcribed without `stop()`.
    private var endedEarly = false
    private var generation: UUID?
    private var outputContinuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation?
    private var inferenceTask: Task<MLXDecodingResult, Error>?
    private var pendingCaptureError: Error?

    public init(
        model: MLXSpeechModel,
        prefersBuiltInMicrophone: @escaping @Sendable () -> Bool,
        onPreparation: @escaping PreparationHandler = { _ in },
        shouldSkipSilentShortAudio: @escaping @Sendable () -> Bool = { false },
        onMetrics: @escaping MetricsHandler = { _ in }
    ) {
        self.model = model
        capture = MLXAudioCapture(prefersBuiltInMicrophone: prefersBuiltInMicrophone)
        decoder = NativeMLXSpeechDecoder(
            model: model,
            onPreparation: onPreparation
        )
        self.onMetrics = onMetrics
        self.shouldSkipSilentShortAudio = shouldSkipSilentShortAudio
    }

    init(
        model: MLXSpeechModel,
        capture: any MLXAudioCapturing,
        decoder: any MLXSpeechDecoding,
        shouldSkipSilentShortAudio: @escaping @Sendable () -> Bool = { false },
        onMetrics: @escaping MetricsHandler = { _ in }
    ) {
        self.model = model
        self.capture = capture
        self.decoder = decoder
        self.onMetrics = onMetrics
        self.shouldSkipSilentShortAudio = shouldSkipSilentShortAudio
    }

    public func prepare(contextualStrings: [String]) async throws {
        self.contextualStrings = Array(contextualStrings.prefix(100))
        try await decoder.prepare()
        isPrepared = true
    }

    public func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        guard isPrepared else {
            throw MLXSpeechRecognizerError.notPrepared
        }
        guard !isCapturing, inferenceTask == nil else {
            throw MLXSpeechRecognizerError.alreadyRunning
        }
        pendingCaptureError = nil
        hasStarted = false
        endedEarly = false

        let pair = AsyncThrowingStream<TranscriptEvent, Error>.makeStream(
            bufferingPolicy: .unbounded
        )
        // Claimed before the capture is awaited: start() now suspends while the
        // engine proves it delivers audio, and a cancel() landing in that window
        // must win instead of being overwritten when this resumes.
        let generation = UUID()
        self.generation = generation
        outputContinuation = pair.continuation
        isCapturing = true
        do {
            try await capture.start { [weak self] error in
                Task {
                    await self?.handleCaptureFailure(error, generation: generation)
                }
            }
        } catch {
            guard self.generation == generation else { throw takeoverError() }
            finish(generation: generation, throwing: error)
            isCapturing = false
            throw error
        }
        // Whatever took over has stopped this capture, and a newer start may have it by now.
        guard self.generation == generation else { throw takeoverError() }
        hasStarted = true
        return pair.stream
    }

    /// Why a `start()` that lost its generation during the capture-readiness
    /// wait ended: a capture failure has an error worth showing, while a
    /// `cancel()` is a plain cancellation. Either beats the teardown error the
    /// aborted capture produced, which describes the teardown, not the cause.
    private func takeoverError() -> Error {
        if let pendingCaptureError {
            self.pendingCaptureError = nil
            return pendingCaptureError
        }
        return CancellationError()
    }

    public func stop() async throws {
        // The stream already carries the words heard and why listening ended.
        if endedEarly { return }
        guard isCapturing, let generation else {
            throw MLXSpeechRecognizerError.notRunning
        }
        isCapturing = false
        try await transcribe(generation: generation)
    }

    /// Ends the capture and streams its transcript, followed by `interruption`
    /// when the capture ended on its own.
    private func transcribe(
        generation activeGeneration: UUID, endedBy interruption: Error? = nil
    ) async throws {
        do {
            let audio = try capture.stop()
            guard audio.duration >= 0.08 else {
                throw MLXSpeechRecognizerError.emptyAudio
            }
            if shouldSkipSilentShortAudio(),
                MLXShortAudioSilenceAssessment.isSilent(
                    samples: audio.samples,
                    sampleRate: audio.sampleRate
                )
            {
                throw MLXSpeechRecognizerError.emptyAudio
            }

            let context = contextualStrings
            let decoder = decoder
            let task = Task {
                try await decoder.transcribe(
                    samples: audio.samples,
                    contextualStrings: context
                )
            }
            inferenceTask = task
            let result = try await task.value
            try Task.checkCancellation()
            guard generation == activeGeneration else {
                throw CancellationError()
            }
            guard !result.text.isEmpty else {
                throw MLXSpeechRecognizerError.modelOutputMissing
            }

            outputContinuation?.yield(
                TranscriptEvent(
                    text: result.text,
                    startTime: 0,
                    duration: audio.duration,
                    isFinal: true
                )
            )
            onMetrics(
                MLXTranscriptionMetrics(
                    model: model,
                    audioDuration: audio.duration,
                    inferenceDuration: result.inferenceDuration,
                    peakMemoryGB: result.peakMemoryGB
                )
            )
            finish(generation: activeGeneration, throwing: interruption)
        } catch {
            finish(generation: activeGeneration, throwing: interruption ?? error)
            throw error
        }
    }

    public func cancel() async {
        let task = inferenceTask
        generation = nil
        isCapturing = false
        endedEarly = false
        pendingCaptureError = nil
        capture.cancel()
        task?.cancel()
        outputContinuation?.finish()
        outputContinuation = nil
        _ = await task?.result
        inferenceTask = nil
    }

    public func shutdown() async {
        await cancel()
        isPrepared = false
        await decoder.unload()
    }

    private func handleCaptureFailure(_ error: Error, generation: UUID) async {
        guard self.generation == generation, isCapturing else { return }
        isCapturing = false
        guard hasStarted else {
            capture.cancel()
            pendingCaptureError = error
            finish(generation: generation, throwing: error)
            return
        }
        endedEarly = true
        // A transcription failure ends the stream with `error` as well.
        try? await transcribe(generation: generation, endedBy: error)
    }

    private func finish(generation: UUID, throwing error: Error? = nil) {
        guard self.generation == generation else { return }
        self.generation = nil
        inferenceTask = nil
        if let error {
            outputContinuation?.finish(throwing: error)
        } else {
            outputContinuation?.finish()
        }
        outputContinuation = nil
    }
}
