import AVFAudio
import Foundation
import Synchronization
import VoiceCore
import VoiceMLXRuntime

public enum MLXSpeechModelTier: String, CaseIterable, Sendable {
    case small
    case large
}

/// How the spoken voice is defined. Each mode maps to a different Qwen3-TTS
/// checkpoint variant, so changing mode can require a different download.
public enum MLXVoiceConfiguration: Equatable, Sendable {
    /// A built-in speaker, optionally styled ("calm and slow").
    case preset(MLXSpeechVoice, style: String?)
    /// A brand-new voice created from a natural-language description.
    case designed(description: String)
    /// A zero-shot clone of the reference clip; the optional style can steer
    /// delivery (for example an accent) at the cost of per-utterance
    /// reconditioning.
    case cloned(referenceAudioURL: URL, transcript: String, style: String?)
}

/// The model architecture behind a checkpoint. Qwen3-TTS has built-in preset
/// speakers and streams audio while decoding; Breeze TTS 2 defines every voice
/// from a description or a reference clip and returns each utterance whole.
public enum MLXSpeechModelFamily: String, Sendable {
    case qwen3
    case breeze
}

/// Opt-in local speech checkpoints. Selecting one downloads the pinned
/// snapshot from Hugging Face; synthesis then runs entirely on this Mac.
public enum MLXSpeechCheckpoint: String, CaseIterable, Identifiable, Sendable {
    case customVoiceSmall
    case customVoiceLarge
    case baseSmall
    case baseLarge
    case voiceDesignLarge
    /// Breeze TTS 2 3.5B at 4-bit: first among open-weight models on the
    /// Artificial Analysis speech arena (Aug 2026). One checkpoint serves every
    /// voice mode. Experimental: the loader is pinned to an untagged commit and
    /// the weights are licensed for research and non-commercial use only.
    case breezeExperimental

    public var id: String { rawValue }

    public var family: MLXSpeechModelFamily {
        switch self {
        case .customVoiceSmall, .customVoiceLarge, .baseSmall, .baseLarge, .voiceDesignLarge:
            .qwen3
        case .breezeExperimental:
            .breeze
        }
    }

    /// VoiceDesign ships only as a 1.7B checkpoint, so described voices ignore
    /// the selected tier.
    public static func checkpoint(
        tier: MLXSpeechModelTier,
        configuration: MLXVoiceConfiguration
    ) -> MLXSpeechCheckpoint {
        switch configuration {
        case .preset:
            tier == .small ? .customVoiceSmall : .customVoiceLarge
        case .designed:
            .voiceDesignLarge
        case .cloned:
            tier == .small ? .baseSmall : .baseLarge
        }
    }

    public var displayName: String {
        switch self {
        case .customVoiceSmall:
            "Qwen3-TTS 0.6B CustomVoice · 8-bit"
        case .customVoiceLarge:
            "Qwen3-TTS 1.7B CustomVoice · 8-bit"
        case .baseSmall:
            "Qwen3-TTS 0.6B Base · 8-bit"
        case .baseLarge:
            "Qwen3-TTS 1.7B Base · 8-bit"
        case .voiceDesignLarge:
            "Qwen3-TTS 1.7B VoiceDesign · 8-bit"
        case .breezeExperimental:
            "Breeze TTS 2 3.5B · 4-bit (experimental)"
        }
    }

    public var repositoryID: String {
        switch self {
        case .customVoiceSmall:
            "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit"
        case .customVoiceLarge:
            "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit"
        case .baseSmall:
            "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit"
        case .baseLarge:
            "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit"
        case .voiceDesignLarge:
            "mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-8bit"
        case .breezeExperimental:
            "mlx-community/Breeze-TTS-2-mlx-4bit"
        }
    }

    /// An immutable Hugging Face snapshot, rather than a moving `main` branch.
    public var revision: String {
        switch self {
        case .customVoiceSmall:
            "049ef77fe8816b536193c0c25f9a214d17921282"
        case .customVoiceLarge:
            "41d3337e8b7f2843a75841595fc14e4b9a7a4b96"
        case .baseSmall:
            "50f45ef0047cde7e84c2ef04326acb8ada2436a7"
        case .baseLarge:
            "e7dd0585652209fa0d7783659aad4e8a324de11c"
        case .voiceDesignLarge:
            "f90d617701d9f7f4ca499291e0b57f2b3c2fd2ee"
        case .breezeExperimental:
            "3a06d26b172ea4ae1da2f42d708383e9c79d5526"
        }
    }

    public var approximateDownload: String {
        switch self {
        case .customVoiceSmall, .baseSmall:
            "about 1.1 GB"
        case .customVoiceLarge, .baseLarge, .voiceDesignLarge:
            "about 2.4 GB"
        case .breezeExperimental:
            "about 3.0 GB"
        }
    }
}

/// The Qwen3-TTS checkpoints' built-in English speakers.
public enum MLXSpeechVoice: String, CaseIterable, Identifiable, Sendable {
    case ryan = "Ryan"
    case aiden = "Aiden"

    public var id: String { rawValue }

    public var displayName: String { rawValue }

    /// The checkpoint's other speaker, who reads what the narrator does not.
    public var counterpart: MLXSpeechVoice {
        switch self {
        case .ryan: .aiden
        case .aiden: .ryan
        }
    }

    /// Breeze TTS 2 has no preset speakers; the app seeds a described voice
    /// from this when switching engines away from a preset.
    public var designInstruction: String {
        switch self {
        case .ryan:
            "A calm, clear adult male English narrator"
        case .aiden:
            "A warm, friendly adult male English voice"
        }
    }
}

public enum MLXSpeechOutputError: LocalizedError, Sendable, Equatable {
    case noAudioProduced
    case presetVoiceUnsupported(MLXSpeechCheckpoint)

    public var errorDescription: String? {
        switch self {
        case .noAudioProduced:
            "The MLX voice finished without producing audio."
        case .presetVoiceUnsupported(let checkpoint):
            "\(checkpoint.displayName) has no preset speakers; describe or clone a voice."
        }
    }
}

protocol MLXTTSRuntimeServing: Sendable {
    func prepare() async throws
    func synthesize(
        text: String,
        request: MLXTTSVoiceRequest,
        language: String
    ) async throws -> AsyncThrowingStream<MLXTTSAudioChunk, Error>
    func unload() async
}

extension MLXTTSRuntime: MLXTTSRuntimeServing {}

/// Speaks text through a local MLX speech model. Generation is streamed, so
/// playback of the first audio chunk overlaps synthesis of the rest.
public actor MLXSpeechOutput: SpeechOutputting {
    public typealias PreparationHandler = @Sendable (MLXModelPreparationStage) -> Void

    /// The Qwen3-TTS reference implementation samples with top-k 50; the
    /// Swift port's own default disables the cut. Everything else stays at
    /// the loaded checkpoint's defaults.
    public static let defaultSampling = MLXTTSSampling(topK: 50)

    private let runtime: any MLXTTSRuntimeServing
    private let checkpoint: MLXSpeechCheckpoint
    private let player: any SpeechChunkPlaying
    private let sampling: MLXTTSSampling
    private var configuration: MLXVoiceConfiguration
    private var speakTask: Task<Void, Error>?
    private var speakToken: UUID?
    /// The speech whose cancellation may silence the player, readable without
    /// waiting for this actor.
    private let audibleToken = Mutex<UUID?>(nil)

    /// `playbackRate` stretches time without changing pitch: 1.2 reads a
    /// fifth faster and shortens every rest by the same factor. It is read
    /// when playback starts. `playbackVolume` multiplies the amplitude of each
    /// audio sample. It is read for each generated chunk, so a change reaches
    /// audio not yet queued.
    public init(
        checkpoint: MLXSpeechCheckpoint,
        configuration: MLXVoiceConfiguration,
        sampling: MLXTTSSampling = MLXSpeechOutput.defaultSampling,
        playbackRate: @escaping @Sendable () -> Float = { 1 },
        playbackVolume: @escaping @Sendable () -> Double = { 1 },
        onPreparation: @escaping PreparationHandler = { _ in }
    ) {
        self.configuration = configuration
        self.sampling = sampling
        player = SpeechChunkPlayer(rate: playbackRate, volume: playbackVolume)
        self.checkpoint = checkpoint
        runtime = MLXTTSRuntime(
            configuration: MLXTTSConfiguration(
                repositoryID: checkpoint.repositoryID,
                revision: checkpoint.revision,
                modelStoreURL: MLXSpeechRecognizer.modelStoreURL
            ),
            onPreparation: { stage in
                onPreparation(Self.preparationStage(from: stage))
            }
        )
    }

    init(
        runtime: any MLXTTSRuntimeServing,
        configuration: MLXVoiceConfiguration,
        checkpoint: MLXSpeechCheckpoint = .customVoiceSmall,
        sampling: MLXTTSSampling = MLXSpeechOutput.defaultSampling,
        player: any SpeechChunkPlaying = SpeechChunkPlayer()
    ) {
        self.runtime = runtime
        self.player = player
        self.configuration = configuration
        self.checkpoint = checkpoint
        self.sampling = sampling
    }

    /// Downloads the pinned snapshot if needed and loads it into memory.
    public func prepare() async throws {
        try await runtime.prepare()
    }

    /// Applies a voice change that stays on this engine's checkpoint. Changing
    /// mode across checkpoints requires a new engine.
    public func setConfiguration(_ configuration: MLXVoiceConfiguration) {
        self.configuration = configuration
    }

    /// `voiceIdentifier` selects Apple system voices and is ignored here; the
    /// MLX voice is chosen with `setConfiguration`.
    public func speak(_ text: String, voiceIdentifier _: String?) async throws {
        try await speak(
            [SpeechNarrationBlock(role: .narrator, text: text)],
            streaming: true, onStart: {}, onTiming: { _ in }, onSkipped: { _, _ in }
        )
    }

    public func speak(
        _ text: String, voiceIdentifier _: String?,
        onPlaybackStarted: @escaping @Sendable () -> Void
    ) async throws {
        try await speak(
            [SpeechNarrationBlock(role: .narrator, text: text)],
            streaming: true, onStart: {}, onTiming: { _ in }, onSkipped: { _, _ in },
            onPlaybackStarted: onPlaybackStarted)
    }

    /// CLI narration: each block is read in the voice cast for its role. By
    /// default paragraph-sized groups are synthesized ahead of playback and
    /// only their quiet edges are normalized; `streaming` plays audio
    /// during synthesis, as the app does. `onBlock` reports the index of each
    /// block as it starts to be heard.
    public func narrate(
        _ blocks: [SpeechNarrationBlock],
        streaming: Bool = false,
        onStart: @escaping @Sendable () -> Void = {},
        onTiming: @escaping @Sendable (SpeechSegmentTiming) -> Void = { _ in },
        onSkipped: @escaping @Sendable (Int, SpeechSegmentSkipReason) -> Void = { _, _ in },
        onBlock: @escaping @Sendable (Int) -> Void = { _ in },
        onPlaybackStarted: @escaping @Sendable () -> Void = {}
    ) async throws {
        try await speak(
            blocks, streaming: streaming, onStart: onStart, onTiming: onTiming,
            onSkipped: onSkipped, onBlock: onBlock, onPlaybackStarted: onPlaybackStarted)
    }

    /// Pauses the player timeline without discarding its scheduled buffers.
    /// Synthesis can fill the existing bounded queue, then waits for playback.
    public func togglePause() -> Bool {
        guard speakTask != nil else { return false }
        return player.togglePause()
    }

    private func speak(
        _ blocks: [SpeechNarrationBlock],
        streaming: Bool,
        onStart: @escaping @Sendable () -> Void,
        onTiming: @escaping @Sendable (SpeechSegmentTiming) -> Void,
        onSkipped: @escaping @Sendable (Int, SpeechSegmentSkipReason) -> Void,
        onBlock: @escaping @Sendable (Int) -> Void = { _ in },
        onPlaybackStarted: @escaping @Sendable () -> Void = {}
    ) async throws {
        let utterances = Self.utterances(
            for: blocks, voices: .cast(narrator: configuration), sampling: sampling,
            streaming: streaming
        )
        guard !utterances.isEmpty else { return }
        if checkpoint.family == .breeze, case .preset = configuration {
            throw MLXSpeechOutputError.presetVoiceUnsupported(checkpoint)
        }
        await stopImmediately()

        let token = UUID()
        speakToken = token
        audibleToken.withLock { $0 = token }
        let runtime = runtime
        let player = player
        let task = Task {
            try await SpeechNarration.run(
                utterances: utterances, runtime: runtime, player: player, streaming: streaming,
                onTiming: onTiming, onSkipped: onSkipped, onBlock: onBlock,
                onPlaybackStarted: onPlaybackStarted)
        }
        speakTask = task
        onStart()
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                // The model can take a moment to notice, and the listener may
                // already be dictating, so the player stops without it. Stopping
                // can wait for the audio system, and the microphone must not.
                DispatchQueue.global(qos: .userInteractive).async { [self] in
                    audibleToken.withLock { if $0 == token { player.stop() } }
                }
            }
        } catch {
            // A different token means a newer speaker already took over the
            // player (and stopped this one); tearing it down here would cut
            // that speaker off.
            if speakToken == token {
                speakTask = nil
                speakToken = nil
                player.stop()
            }
            throw error
        }
        if speakToken == token {
            speakTask = nil
            speakToken = nil
        }
    }

    public func stopImmediately() async {
        let task = speakTask
        speakTask = nil
        speakToken = nil
        task?.cancel()
        player.stop()
        if let task {
            _ = await task.result
        }
    }

    /// Stops playback and releases the model when the user switches back to
    /// the system voice.
    public func unload() async {
        await stopImmediately()
        await runtime.unload()
    }

    /// Segments each block and casts its voice. Blocks are paragraph-sized,
    /// so within the budget each is one utterance and the voice cannot change
    /// inside it; the rest after a block comes from its role. Streaming plays
    /// audio during synthesis and adds no rests.
    static func utterances(
        for blocks: [SpeechNarrationBlock], voices: MLXNarrationVoices,
        sampling: MLXTTSSampling = defaultSampling, streaming: Bool
    ) -> [SpeechUtterance] {
        var result: [SpeechUtterance] = []
        for (blockIndex, block) in blocks.enumerated() {
            let request = voiceRequest(
                for: voices.configuration(for: block.role), sampling: sampling)
            let segments: [SpeechTextSegmenter.NarrationSegment] =
                streaming
                ? SpeechTextSegmenter.segments(for: block.text).map {
                    SpeechTextSegmenter.NarrationSegment(text: $0, pauseAfter: 0)
                }
                : SpeechTextSegmenter.narration(for: block.text)
            for (index, segment) in segments.enumerated() {
                let last = index == segments.count - 1
                let rest = last && !streaming ? block.role.pauseAfter : segment.pauseAfter
                result.append(
                    SpeechUtterance(
                        block: blockIndex, text: segment.text, role: block.role, request: request,
                        pauseAfter: rest
                    )
                )
            }
        }
        if let final = result.popLast() {
            result.append(
                SpeechUtterance(
                    block: final.block, text: final.text, role: final.role, request: final.request,
                    pauseAfter: 0
                )
            )
        }
        return result
    }

    /// Builds the runtime request for a configuration. A preset with a style
    /// becomes "Ryan, calm and slow." per the Qwen3-TTS prompt convention.
    static func voiceRequest(
        for configuration: MLXVoiceConfiguration, sampling: MLXTTSSampling = defaultSampling
    ) -> MLXTTSVoiceRequest {
        switch configuration {
        case .preset(let voice, let style):
            guard let style = Self.normalized(style) else {
                return MLXTTSVoiceRequest(voiceInstruction: voice.rawValue, sampling: sampling)
            }
            let punctuated = style.hasSuffix(".") ? style : style + "."
            return MLXTTSVoiceRequest(
                voiceInstruction: "\(voice.rawValue), \(punctuated)", sampling: sampling
            )
        case .designed(let description):
            return MLXTTSVoiceRequest(
                voiceInstruction: Self.normalized(description), sampling: sampling
            )
        case .cloned(let referenceAudioURL, let transcript, let style):
            return MLXTTSVoiceRequest(
                voiceInstruction: Self.normalized(style),
                referenceAudioURL: referenceAudioURL,
                referenceTranscript: transcript,
                sampling: sampling
            )
        }
    }

    private static func normalized(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func preparationStage(
        from stage: MLXTTSPreparationStage
    ) -> MLXModelPreparationStage {
        switch stage {
        case .downloading(let fraction):
            .downloading(fraction: fraction)
        case .loading:
            .loading
        case .ready:
            .ready
        @unknown default:
            .loading
        }
    }
}

/// Schedules Float32 mono chunks onto one AVAudioPlayerNode as they arrive.
/// AVAudioPlayerNode invokes completion handlers on an internal queue, so
/// player and buffer-credit state are independently locked.
final class SpeechChunkPlayer: SpeechChunkPlaying, @unchecked Sendable {
    // Enough queued chunks to hide scheduling jitter without allowing
    // synthesis to retain an entire long response ahead of playback.
    private static let maximumScheduledBufferCount = 4

    private let lock = NSLock()
    private let bufferQueue = PlaybackBufferQueue(
        capacity: SpeechChunkPlayer.maximumScheduledBufferCount
    )
    private let rate: @Sendable () -> Float
    private let volume: @Sendable () -> Double
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var isPaused = false

    /// `rate` is a playback speed multiplier applied by a pitch-preserving
    /// time stretch; 1 plays the model's audio as generated.
    init(
        rate: @escaping @Sendable () -> Float = { 1 },
        volume: @escaping @Sendable () -> Double = { 1 }
    ) {
        self.rate = rate
        self.volume = volume
    }

    var idleSeconds: Double { bufferQueue.idleSeconds }

    func enqueue(samples: [Float], sampleRate: Double) async throws {
        guard !samples.isEmpty else { return }
        let buffer = try makeBuffer(samples: samples, sampleRate: sampleRate)
        let reservation = try await bufferQueue.reserve()
        do {
            try withLock {
                try Task.checkCancellation()
                let node = try activeNode(for: buffer.format)
                node.scheduleBuffer(
                    buffer,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    self?.bufferQueue.complete(reservation)
                }
                if !isPaused { node.play() }
            }
        } catch {
            bufferQueue.complete(reservation)
            throw error
        }
    }

    /// Resolves once every scheduled buffer has been played back, or throws
    /// CancellationError if stop() interrupts the wait.
    func awaitPlaybackCompletion() async throws {
        try await bufferQueue.awaitDrain()
    }

    func mark(_ action: @escaping @Sendable () -> Void) { bufferQueue.mark(action) }

    func togglePause() -> Bool {
        withLock {
            isPaused.toggle()
            bufferQueue.setPaused(isPaused)
            if isPaused {
                node?.pause()
            } else {
                node?.play()
            }
            return isPaused
        }
    }

    func stop() {
        let (node, engine) = withLock {
            let captured = (self.node, self.engine)
            self.node = nil
            self.engine = nil
            format = nil
            isPaused = false
            return captured
        }
        // Stopping can fire completion handlers synchronously, so invalidate
        // their reservations before touching the node. They then stay stale
        // even if playback restarts immediately.
        bufferQueue.cancel()
        node?.stop()
        engine?.stop()
    }

    /// Must be called with the lock held.
    private func activeNode(for format: AVAudioFormat) throws -> AVAudioPlayerNode {
        if let node, let engine, engine.isRunning, self.format == format {
            return node
        }
        node?.stop()
        engine?.stop()

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        let rate = rate()
        if rate == 1 {
            engine.connect(node, to: engine.mainMixerNode, format: format)
        } else {
            // A larger overlap costs a little CPU and keeps stretched speech
            // free of the warble the default window shows above about 1.3x.
            let stretch = AVAudioUnitTimePitch()
            stretch.rate = rate
            stretch.overlap = 16
            engine.attach(stretch)
            engine.connect(node, to: stretch, format: format)
            engine.connect(stretch, to: engine.mainMixerNode, format: format)
        }
        try engine.start()
        self.engine = engine
        self.node = node
        self.format = format
        return node
    }

    func makeBuffer(
        samples: [Float],
        sampleRate: Double
    ) throws -> AVAudioPCMBuffer {
        guard
            let format = AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: 1
            ),
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
            ),
            let channel = buffer.floatChannelData?.pointee
        else {
            throw MLXSpeechRecognizerError.invalidAudioFormat
        }
        let volume = volume()
        if volume == 1 {
            samples.withUnsafeBufferPointer { pointer in
                guard let base = pointer.baseAddress else { return }
                channel.update(from: base, count: samples.count)
            }
        } else {
            for (index, sample) in samples.enumerated() {
                channel[index] = Float(Double(sample) * volume)
            }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
