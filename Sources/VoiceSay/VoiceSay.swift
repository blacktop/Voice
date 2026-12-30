import ArgumentParser
import Foundation
import Synchronization
import VoiceMLX
import VoiceMLXRuntime
import VoiceNotifications
import VoicePlatform

/// `say`-shaped CLI for Voice's local Qwen3-TTS voices, so agents and scripts
/// can use the same on-device speech the app uses.
struct VoiceSay: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "voice-say",
        abstract: "Speak text with Voice's local Qwen3-TTS models.",
        discussion: """
            With no options the command speaks in the voice Voice's Settings is \
            configured to use, reusing the checkpoint the app already \
            downloaded. If the app selects Breeze, the CLI uses Qwen3 instead; \
            Breeze requires --engine breeze with --describe or --clone. \
            Each option overrides only what it names. --engine system uses a \
            voice built into macOS instead.

            While Voice is running, speech takes turns with everything else \
            Voice says, and never plays during a dictation: a dictation stops it, \
            and it starts again from the beginning afterwards, or from the \
            current paragraph after more than two minutes.

            Text comes from the operands, --file (UTF-8 text or Markdown), or \
            standard input. Operands are spoken as plain text and streamed. \
            Files and stdin use Markdown narration, which prepares a paragraph ahead of \
            playback, summarizes code blocks and URLs, and leaves a longer rest \
            between paragraphs. Headings, quotations, and the labels standing \
            in for omitted material are read by the checkpoint's other preset \
            speaker. --speed stretches playback without changing pitch. Use \
            --stream for lower startup latency without pause normalization, \
            and --timings to diagnose synthesis speed and playback gaps.

            In interactive --file mode, Space pauses/resumes without Enter. \
            --announce-pause adds spoken feedback; --no-controls disables keys. \
            Tables are announced briefly rather than read cell by cell.

            The first use of a checkpoint downloads it from Hugging Face \
            into ~/Library/Application Support/io.blacktop.Voice/MLXModels; \
            synthesis then runs entirely on this Mac. --notify posts a short \
            text preview after acquiring the speech lock; --notify-push also \
            sends that notification to the configured ntfy server.
            """,
        version: "0.1.1"
    )

    // Default parsing, not .captureForPassthrough: the latter swallows --help
    // and every other flag into the text. Text beginning with a dash still
    // works after the conventional `--` separator.
    @Argument(help: "The text to speak. Read from stdin when omitted.")
    var words: [String] = []

    @Option(
        name: [.short, .long],
        help: "Read a UTF-8 text/Markdown document, up to 4 MiB (- for stdin).",
        completion: .file())
    var file: String?

    @Option(
        name: .long,
        help: ArgumentHelp(
            """
            Play an audio file (- for stdin) instead of speaking text, taking \
            turns with other speech.
            """,
            valueName: "path"),
        completion: .file())
    var play: String?

    @Flag(
        name: .long,
        help: "Start playing before each segment is fully synthesized, without adjusting pauses.")
    var stream = false

    @Flag(
        name: .long,
        help: "Report per-segment synthesis, audio, silence trimming, and queue timings to stderr.")
    var timings = false

    @Flag(name: .long, help: "Disable Space pause/resume controls for file narration.")
    var noControls = false

    @Flag(name: .long, help: "Say 'Paused' with the system voice when Space pauses file narration.")
    var announcePause = false

    @Option(
        name: .long,
        help: """
            Preset speaker: Ryan or Aiden. With --engine system, the name of a \
            macOS voice from say -v '?'.
            """,
        completion: .list(MLXSpeechVoice.allCases.map(\.rawValue))
    )
    var voice: String?

    @Option(
        name: .long,
        help: "Model tier: small (0.6B, fast) or large (1.7B, higher quality).",
        completion: .list(MLXSpeechModelTier.allCases.map(\.rawValue))
    )
    var tier: String?

    @Option(
        name: .long,
        help: """
            Speech engine. Breeze TTS 2 is experimental, has no preset speakers \
            (use --describe or --clone), and ignores --tier. system uses a voice \
            built into macOS and loads no model.
            """
    )
    var engine: Engine?

    @Option(name: .long, help: "Delivery style, for example \"calm and unhurried\".")
    var style: String?

    @Option(
        name: .long,
        help: """
            Sampling temperature, 0 to 1.5. Lower keeps the voice steadier from \
            one utterance to the next; higher is more expressive. The model's \
            own default is 0.9.
            """
    )
    var temperature: Float = 0.6

    @Option(
        name: .long,
        help: """
            Playback speed, 0.5 to 2. Stretches time without changing pitch, \
            so 1.2 reads a fifth faster and shortens every pause the same way.
            """
    )
    var speed: Float = 1

    @Option(
        name: .long,
        parsing: .unconditional,
        help: "Linear playback volume, greater than 0 and at most 1 (default: 1.0).",
        transform: { value in
            guard let volume = Double(value), volume.isFinite, volume > 0, volume <= 1 else {
                throw ValidationError("--volume must be a number greater than 0 and at most 1.")
            }
            return volume
        }
    )
    var volume: Double = 1

    @Option(
        name: .long,
        help: """
            Restart the sampler from this seed for every utterance, so a \
            document narrates the same way each time and the opening of each \
            utterance draws the same noise. Breeze ignores it.
            """
    )
    var seed: UInt64?

    @Option(
        name: .long,
        help: "Create a voice from a description. Always uses the 1.7B VoiceDesign model."
    )
    var describe: String?

    @Option(
        name: .long,
        help: ArgumentHelp("Clone from a 3-10s reference clip.", valueName: "path"),
        completion: .file()
    )
    var clone: String?

    @Option(name: .long, help: "The exact words spoken in the reference clip.")
    var cloneTranscript: String?

    @Flag(name: .shortAndLong, help: "Suppress model and progress output.")
    var quiet = false

    @Flag(
        name: .long,
        help: "Queue behind another instance instead of skipping when one is speaking."
    )
    var wait = false

    @Flag(name: .long, help: "List the preset voices and model tiers, then exit.")
    var listVoices = false

    @OptionGroup var notification: VoiceSayNotificationOptions

    mutating func validate() throws {
        try validateInput()
        try validateSampling()
        try validateVoiceNames()
        try validateBreeze()
        try validateModelOptions()
        try validatePlay()
        try validateClone()
    }

    private func validateInput() throws {
        if announcePause, file == nil || noControls {
            throw ValidationError(
                "--announce-pause requires --file with terminal controls enabled.")
        }
        if file != nil, !words.isEmpty {
            throw ValidationError("Choose either --file or text arguments, not both.")
        }
    }

    private func validateSampling() throws {
        guard temperature.isFinite, (0...1.5).contains(temperature) else {
            throw ValidationError("--temperature must be between 0 and 1.5.")
        }
        guard speed.isFinite, (0.5...2).contains(speed) else {
            throw ValidationError("--speed must be between 0.5 and 2.")
        }
    }

    private func validateVoiceNames() throws {
        if engine != .system, let voice, Self.parseVoice(voice) == nil {
            let names = MLXSpeechVoice.allCases.map(\.rawValue).joined(separator: ", ")
            throw ValidationError("Unknown voice '\(voice)'. Available: \(names).")
        }
        if let tier, MLXSpeechModelTier(rawValue: tier.lowercased()) == nil {
            throw ValidationError("Unknown tier '\(tier)'. Use small or large.")
        }
    }

    private func validateBreeze() throws {
        guard engine == .breeze else { return }
        if voice != nil {
            throw ValidationError(
                "Breeze TTS 2 has no preset speakers, so --voice does not apply. "
                    + "Describe a voice with --describe or clone one with --clone."
            )
        }
        if tier != nil {
            throw ValidationError(
                "--tier selects a Qwen3-TTS size and does not apply to --engine breeze."
            )
        }
    }

    private func validateModelOptions() throws {
        guard engine == .system || play != nil else { return }
        let options: [(name: String, isUsed: Bool)] = [
            ("--tier", tier != nil), ("--style", style != nil), ("--describe", describe != nil),
            ("--clone", clone != nil), ("--clone-transcript", cloneTranscript != nil),
            ("--seed", seed != nil), ("--stream", stream), ("--timings", timings),
            ("--announce-pause", announcePause),
        ]
        if let unusable = options.first(where: \.isUsed) {
            let user = play == nil ? "--engine system" : "--play"
            throw ValidationError("\(unusable.name) does not apply to \(user).")
        }
    }

    private func validatePlay() throws {
        guard play != nil else { return }
        if !words.isEmpty || file != nil || engine != nil || voice != nil || notification.notify {
            throw ValidationError(
                "--play plays a finished recording, so it takes no text, voice, or notification.")
        }
    }

    private func validateClone() throws {
        if describe != nil, clone != nil {
            throw ValidationError("Choose only one of --describe or --clone.")
        }
        if let clone {
            let transcript = cloneTranscript?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let transcript, !transcript.isEmpty else {
                throw ValidationError(
                    "--clone also needs --clone-transcript with the exact words in the clip."
                )
            }
            // Checked here rather than at synthesis time: the clip is not read
            // until after the checkpoint has downloaded and loaded, so a typo
            // would otherwise cost gigabytes and minutes before failing.
            let path = (clone as NSString).expandingTildeInPath
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw ValidationError("Cannot read the reference clip at \(clone).")
            }
        }
    }

    func run() async throws {
        if listVoices {
            Self.printVoices()
            return
        }

        let source = try speechSource()
        let (blocks, streaming) = play == nil ? try resolveInput() : ([], false)
        let narration = NarrationOptions(
            streaming: streaming,
            timings: timings,
            controls: file != nil && !noControls,
            announcePause: announcePause,
            sampling: MLXTTSSampling(
                temperature: temperature, topK: MLXSpeechOutput.defaultSampling.topK,
                topP: MLXSpeechOutput.defaultSampling.topP, seed: seed),
            speed: speed,
            volume: volume
        )
        let context = try await notification.context(
            environment: ProcessInfo.processInfo.environment)?.confirmingInheritedRex()
        try await Self.speak(
            blocks, source: source, narration: narration, quiet: quiet, wait: wait,
            notification: try context.map {
                try notification.message(context: $0, previewParts: blocks.lazy.map(\.text))
            },
            rexFailure: context?.rexFailure
        )
    }

    private func speechSource() throws -> SpeechSource {
        if let play {
            do {
                guard play != "-" else {
                    return .recording(try .init(reading: .standardInput))
                }
                let file = URL(fileURLWithPath: (play as NSString).expandingTildeInPath)
                return .recording(try .init(copying: file))
            } catch {
                throw ValidationError("Cannot play \(play): \(error.localizedDescription)")
            }
        }
        return engine == .system ? .system(voice: voice) : .model(try modelOptions())
    }

    private func modelOptions() throws -> VoiceSayOptions {
        let options = try VoiceSayOptions(
            overrides: VoiceSayOverrides(
                voice: voice.flatMap(Self.parseVoice),
                family: engine.flatMap(\.family),
                tier: tier.flatMap { MLXSpeechModelTier(rawValue: $0.lowercased()) },
                style: style,
                description: describe,
                cloneURL: clone.map { URL(fileURLWithPath: $0) },
                cloneTranscript: cloneTranscript
            ),
            defaults: .fromAppPreferences()
        ).validated()

        // The app persists voice settings before validating them, so an
        // inherited clone can carry an unusable clip or empty transcript.
        // Reject it now: synthesis only reads the clip after loading the
        // checkpoint, which is a multi-gigabyte download on a cold cache.
        if case .cloned(let referenceURL, let transcript, _) = options.configuration {
            guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError(
                    "The cloned voice from Settings has no transcript. Pass "
                        + "--clone-transcript, or choose a preset with --voice."
                )
            }
            guard FileManager.default.isReadableFile(atPath: referenceURL.path) else {
                throw ValidationError(
                    "Cannot read the reference clip from Settings at "
                        + "\(referenceURL.path(percentEncoded: false))."
                )
            }
        }
        return options
    }

    private enum SpeechSource {
        case model(VoiceSayOptions)
        /// The macOS voice with this name, or the user's own choice.
        case system(voice: String?)
        case recording(NotificationSystemSpeech.Recording)
    }

    /// Delivery flags that only matter once text and voice are resolved.
    private struct NarrationOptions {
        var streaming: Bool
        var timings: Bool
        var controls: Bool
        var announcePause: Bool
        var sampling: MLXTTSSampling
        var speed: Float
        var volume: Double
    }

    private static func speak(
        _ blocks: [SpeechNarrationBlock],
        source: SpeechSource,
        narration: NarrationOptions,
        quiet: Bool,
        wait: Bool,
        notification: NotificationMessage?,
        rexFailure: String?
    ) async throws {
        // The MLX runtime prints model diagnostics to stdout. Speaking produces
        // no stdout output of its own, so keep stdout clean for callers that
        // pipe this command: show the diagnostics on stderr, or drop them under
        // --quiet.
        let discard = quiet ? open("/dev/null", O_WRONLY) : -1
        dup2(discard >= 0 ? discard : STDERR_FILENO, STDOUT_FILENO)
        if discard >= 0 { close(discard) }

        // A queued announcement is stale by the time it is heard, so several
        // firing at once should collapse to one rather than becoming minutes of
        // backlog; --wait is for callers that want the utterance regardless.
        let busyMessage =
            wait
            ? "waiting for another voice-say to finish…"
            : "another voice-say is speaking; skipped. Use --wait to queue."
        let progress = NarrationProgress()
        let (narrate, unload) = narrator(
            source, narration: narration, progress: progress, quiet: quiet)
        let result: Result<Void, any Error>
        do {
            // Skipping is the requested behaviour, not a failure, so the result
            // is discarded and the exit status stays 0.
            try await VoiceSayNotificationFlow.run(
                message: notification,
                whenBusy: wait ? .wait : .skip,
                onContended: { if !quiet { note(busyMessage) } },
                turn: { body in
                    let outcome = try await SpeechTurn.take(
                        wait: wait,
                        onWaiting: {
                            if !quiet { note("waiting for Voice to finish speaking or dictating…") }
                        },
                        onStart: { progress.microphoneClosed() },
                        onStop: { progress.microphoneOpened() },
                        body: body)
                    switch outcome {
                    case .spoke: break
                    case .stopped: if !quiet { note("stopped from Voice's menu") }
                    case .busy: if !quiet { note(busyMessage) }
                    case .unavailable: try await body()
                    }
                },
                report: { note($0) },
                post: { message in
                    var response = try await NotificationClient.send(.post(message))
                    if let rexFailure { response.failures.append(rexFailure) }
                    return response
                },
                speak: {
                    let start = progress.begin()
                    defer { progress.end() }
                    if start.isRepeat, !quiet {
                        let place = start.block == 0 ? "the beginning" : "the current paragraph"
                        note("speaking again from \(place)")
                    }
                    try await narrate(Array(blocks[start.block...]), start)
                }
            )
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await unload()
        try result.get()
    }

    /// Reads blocks aloud, the first of which is at `start` in the text.
    private typealias Narrate =
        @Sendable (_ blocks: [SpeechNarrationBlock], _ start: NarrationProgress.Start)
        async throws -> Void

    private static func narrator(
        _ source: SpeechSource, narration: NarrationOptions, progress: NarrationProgress,
        quiet: Bool
    ) -> (narrate: Narrate, unload: () async -> Void) {
        switch source {
        case .recording(let recording):
            let narrate: Narrate = { _, _ in
                try await NotificationSystemSpeech.play(
                    recording, volume: narration.volume, speed: Double(narration.speed))
            }
            return (narrate, {})
        case .system(let voice):
            let narrate: Narrate = { blocks, start in
                if !start.isRepeat, !quiet {
                    note("using macOS voice \(voice ?? "from System Settings")")
                }
                for (index, block) in blocks.enumerated() {
                    progress.reached(start.block + index)
                    try await NotificationSystemSpeech.speak(
                        block.text, voice: voice, volume: narration.volume,
                        speed: Double(narration.speed), onStarted: {})
                }
            }
            return (narrate, {})
        case .model(let options):
            // One output for every attempt, so starting over does not load the
            // model again.
            let output = MLXSpeechOutput(
                checkpoint: options.checkpoint,
                configuration: options.configuration,
                sampling: narration.sampling,
                playbackRate: { [speed = narration.speed] in speed },
                playbackVolume: { [volume = narration.volume] in volume },
                onPreparation: { stage in
                    guard !quiet else { return }
                    report(stage)
                }
            )
            let narrate: Narrate = { blocks, start in
                if !start.isRepeat, !quiet {
                    describe(options, narration: narration, blocks: blocks)
                }
                try await synthesize(
                    blocks, output: output, narration: narration, progress: progress,
                    firstBlock: start.block, quiet: quiet)
            }
            return (narrate, { await output.unload() })
        }
    }

    /// Announced only once it is this instance's turn, so a skipped one never
    /// prints as though it were speaking.
    private static func describe(
        _ options: VoiceSayOptions, narration: NarrationOptions, blocks: [SpeechNarrationBlock]
    ) {
        note("using \(options.checkpoint.displayName) · \(describe(options.configuration))")
        if let second = MLXNarrationVoices.cast(narrator: options.configuration).secondSpeaker,
            blocks.contains(where: { $0.role != .narrator })
        {
            note("headings, quotes, and asides: voice \(second.displayName)")
        }
        let seed = narration.sampling.seed.map { " · seed \($0)" } ?? ""
        let speed = narration.speed == 1 ? "" : " · speed \(narration.speed)x"
        note("temperature \(narration.sampling.temperature ?? 0.9)\(seed)\(speed)")
    }

    private static func synthesize(
        _ blocks: [SpeechNarrationBlock],
        output: MLXSpeechOutput,
        narration: NarrationOptions,
        progress: NarrationProgress,
        firstBlock: Int,
        quiet: Bool
    ) async throws {
        let started = ContinuousClock.now
        try await output.prepare()
        if narration.timings {
            let elapsed = started.duration(to: .now) / .seconds(1)
            note(String(format: "model preparation: %.2fs", elapsed))
        }
        let terminal = narration.controls ? VoiceSayTerminal() : nil
        defer { terminal?.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            if let terminal {
                group.addTask {
                    await listenForPause(
                        terminal, output: output, progress: progress,
                        announce: narration.announcePause, volume: Float(narration.volume)
                    )
                }
            }
            defer { group.cancelAll() }
            try await output.narrate(
                blocks, streaming: narration.streaming,
                onStart: {
                    if terminal?.start() == true, !quiet {
                        note("Space: pause/resume · Ctrl-C: stop")
                    }
                },
                onTiming: { if narration.timings { report($0) } },
                onSkipped: { index, reason in
                    note("skipped segment \(index) (\(reason.rawValue))")
                },
                onBlock: { progress.reached(firstBlock + $0) }
            )
        }
    }

    private static func report(_ timing: SpeechSegmentTiming) {
        let format =
            "segment %d (%@): synthesis %.2fs · audio %.2fs · trimmed %.2fs"
            + " · longest internal quiet %.2fs · queue wait %.2fs"
            + " · playback idle total %.2fs"
        note(
            String(
                format: format,
                timing.index, timing.role.rawValue,
                timing.generationSeconds, timing.audioSeconds,
                timing.trimmedSeconds, timing.longestInternalSilenceSeconds,
                timing.queueWaitSeconds, timing.playbackIdleSeconds
            )
        )
    }

    private static func listenForPause(
        _ terminal: VoiceSayTerminal, output: MLXSpeechOutput, progress: NarrationProgress,
        announce: Bool, volume: Float
    ) async {
        let feedback = announce ? await AppleSpeechOutput(playbackVolume: { volume }) : nil
        var announcement: Task<Void, Never>?
        for await _ in terminal.spaces {
            guard !Task.isCancelled else { break }
            announcement?.cancel()
            _ = await announcement?.result
            if progress.isPaused {
                guard progress.resume() else {
                    note("Voice is listening — press Space again when it has finished")
                    continue
                }
                _ = await output.togglePause()
                note("Resumed")
                continue
            }
            guard await output.togglePause() else { continue }
            progress.pause()
            note("Paused — Space to resume")
            if let feedback {
                let spoken = Task {
                    _ = try? await feedback.speak("Paused", voiceIdentifier: nil)
                }
                progress.announcePause(spoken)
                announcement = spoken
            }
        }
        announcement?.cancel()
        _ = await announcement?.result
        await feedback?.stopImmediately()
    }

    /// Progress goes to stderr so stdout stays clean for pipelines. A download
    /// reports many times per percent, so repeats are dropped rather than
    /// filling the terminal with identical lines.
    private static let lastProgressMessage = Mutex<String?>(nil)

    private static func report(_ stage: MLXModelPreparationStage) {
        let message: String
        switch stage {
        case .downloading(let fraction):
            message = "downloading \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .loading:
            message = "loading model"
        case .ready:
            message = "ready"
        }
        let shouldPrint = lastProgressMessage.withLock { last -> Bool in
            guard last != message else { return false }
            last = message
            return true
        }
        guard shouldPrint else { return }
        note(message)
    }

    /// Operands win; otherwise read stdin so `... | voice-say` works.
    func resolveInput() throws -> (blocks: [SpeechNarrationBlock], streaming: Bool) {
        let text = try Self.resolveText(words, file: file)
        let fromOperands = !words.isEmpty
        let blocks =
            fromOperands
            ? (text.isEmpty ? [] : [SpeechNarrationBlock(role: .narrator, text: text)])
            : VoiceSayDocument.blocks(from: text)
        guard !blocks.isEmpty else {
            throw ValidationError(
                "No speakable text remains. Pass text, use --file, or pipe it on stdin.")
        }
        return (blocks, fromOperands || stream)
    }

    static func resolveText(_ words: [String], file: String? = nil) throws -> String {
        if let file, file != "-" {
            let path = (file as NSString).expandingTildeInPath
            return try VoiceSayInput.readFile(path)
        }
        if !words.isEmpty {
            return words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try VoiceSayInput.read(.standardInput)
    }

    private static func describe(_ configuration: MLXVoiceConfiguration) -> String {
        switch configuration {
        case .preset(let voice, let style):
            let styled = style.map { " · \($0)" } ?? ""
            return "voice \(voice.displayName)\(styled)"
        case .designed(let description):
            return "described voice: \(description)"
        case .cloned(let url, _, let style):
            let styled = style.map { " · \($0)" } ?? ""
            return "cloned from \(url.lastPathComponent)\(styled)"
        }
    }

    private static func printVoices() {
        print("Preset voices:")
        for voice in MLXSpeechVoice.allCases {
            print("  \(voice.rawValue)")
        }
        print("")
        print("Tiers:")
        for tier in MLXSpeechModelTier.allCases {
            let checkpoint = MLXSpeechCheckpoint.checkpoint(
                tier: tier,
                configuration: .preset(.ryan, style: nil)
            )
            print("  \(tier.rawValue) — \(checkpoint.displayName)")
            print("      download \(checkpoint.approximateDownload)")
        }
    }

    private static func note(_ message: String) {
        FileHandle.standardError.write(Data("voice-say: \(message)\n".utf8))
    }

    /// Voice names are matched case-insensitively so "aiden" works as well as
    /// the "Aiden" that the model catalogue spells.
    private static func parseVoice(_ name: String) -> MLXSpeechVoice? {
        MLXSpeechVoice.allCases.first {
            $0.rawValue.caseInsensitiveCompare(name) == .orderedSame
        }
    }
}

/// `--engine` values. A CLI-local type rather than `MLXSpeechModelFamily` so
/// the argument spelling can stay stable if the model families are renamed.
enum Engine: String, CaseIterable, ExpressibleByArgument {
    case qwen3
    case breeze
    case system

    var family: MLXSpeechModelFamily? {
        switch self {
        case .qwen3: .qwen3
        case .breeze: .breeze
        case .system: nil
        }
    }
}
