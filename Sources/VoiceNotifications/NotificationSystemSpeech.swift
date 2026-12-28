import AVFAudio
import Darwin
import Foundation

/// Uses the user's macOS Read & Speak voice, including voices that the
/// AVSpeechSynthesizer voice picker does not expose.
public enum NotificationSystemSpeech {
    /// Rendering waits for a whole section, so the first is short to start
    /// playback sooner. Each later one doubles while the previous one plays.
    static let firstRenderedSectionBytes = 128

    struct RenderedSection: Sendable {
        let text: String
        let file: URL
    }

    typealias SectionPlayer =
        @Sendable (RenderedSection, @escaping @Sendable () -> Void) async throws -> Void

    /// At full volume and normal speed say plays each section itself.
    /// Otherwise say only renders each section to a file, and afplay plays it
    /// at `volume` and `speed` without changing pitch, because some voices,
    /// Siri voices among them, ignore say's embedded commands or apply them
    /// partway through a clip.
    public static func speak(
        _ text: String, voice: String? = nil, volume: Double, speed: Double,
        onStarted: @escaping @Sendable () -> Void
    ) async throws {
        guard volume < 1 || speed != 1 else {
            try await NotificationSpeechReplay.speak(text, onStarted: onStarted) { chunk, started in
                try await say(chunk, voice: voice, onStarted: started)
            }
            return
        }
        try await speakRendered(
            text, onStarted: onStarted,
            render: { section in try await say(section.text, voice: voice, to: section.file) },
            play: { section, started in
                let process = playCommand(section.file, volume: volume, speed: speed)
                try await run(process, timeout: timeLimit(section.text), onStarted: started)
            })
    }

    /// A private copy of an audio file, deleted with this value. Whoever asked
    /// for it to be played may delete the original before its turn comes.
    public final class Recording: Sendable {
        let file: URL
        let duration: Duration
        private let directory: PrivateDirectory

        public convenience init(copying original: URL) throws {
            try self.init(name: original.lastPathComponent) { file in
                try FileManager.default.copyItem(at: original, to: file)
            }
        }

        public convenience init(reading input: FileHandle) throws {
            try self.init(name: "recording") { file in
                try Data().write(to: file)
                let output = try FileHandle(forWritingTo: file)
                while let part = try input.read(upToCount: 1 << 20), !part.isEmpty {
                    try output.write(contentsOf: part)
                }
                try output.close()
            }
        }

        private init(name: String, fill: (URL) throws -> Void) throws {
            directory = try PrivateDirectory()
            file = directory.url.appendingPathComponent(name)
            do {
                try fill(file)
                let audio = try AVAudioFile(forReading: file)
                duration = .seconds(Double(audio.length) / audio.processingFormat.sampleRate)
            } catch {
                directory.delete()
                throw error
            }
        }

        deinit { directory.delete() }
    }

    public static func play(_ recording: Recording, volume: Double, speed: Double) async throws {
        try await run(
            playCommand(recording.file, volume: volume, speed: speed),
            timeout: recording.duration / speed * 1.5 + .seconds(15), onStarted: {})
    }

    /// Without `file`, say plays the text itself; with it, say only renders.
    private static func say(
        _ text: String, voice: String?, to file: URL? = nil,
        onStarted: @escaping @Sendable () -> Void = {}
    ) async throws {
        let input = try await BlockingCall.run { try inputFile(Data(text.utf8)) }
        defer { try? input.close() }
        let process = sayCommand(input: input, voice: voice, output: file)
        try await run(process, timeout: timeLimit(text), onStarted: onStarted)
    }

    /// Renders the next section while the current one plays. Each file is
    /// deleted once played, and the private directory holding them when the
    /// replay ends, is cancelled, or fails.
    @concurrent
    static func speakRendered(
        _ text: String, onStarted: @escaping @Sendable () -> Void,
        render: @escaping @Sendable (RenderedSection) async throws -> Void,
        play: @escaping SectionPlayer
    ) async throws {
        try Task.checkCancellation()
        var chunks = try NotificationSpeechChunks(text)
        let directory = try await BlockingCall.run { try PrivateDirectory() }
        defer { directory.delete() }
        var limit = firstRenderedSectionBytes
        var count = 0
        func nextSection() -> RenderedSection? {
            guard let chunk = chunks.nextSpoken(maximumBytes: limit) else { return nil }
            limit = min(limit * 2, NotificationSpeechChunks.maximumBytes)
            count += 1
            return RenderedSection(
                text: chunk, file: directory.url.appendingPathComponent("\(count).aiff"))
        }
        var current = nextSection()
        if let current { try await render(current) }
        var started = onStarted
        while let section = current {
            let following = nextSection()
            async let rendered: Void = renderIfPresent(following, render)
            try await play(section, started)
            started = {}
            try? FileManager.default.removeItem(at: section.file)
            try await rendered
            current = following
        }
    }

    private static func renderIfPresent(
        _ section: RenderedSection?, _ render: @Sendable (RenderedSection) async throws -> Void
    ) async throws {
        if let section { try await render(section) }
    }

    static func sayCommand(input: FileHandle, voice: String? = nil, output: URL?) -> Process {
        let arguments =
            (voice.map { ["-v", $0] } ?? []) + (output.map { ["-o", $0.path] } ?? [])
            + ["-f", "-"]
        return command("/usr/bin/say", arguments, input: input)
    }

    /// `-q 1` selects afplay's high-quality time stretch.
    static func playCommand(_ file: URL, volume: Double, speed: Double) -> Process {
        let rate = speed == 1 ? [] : ["-r", String(speed), "-q", "1"]
        let arguments = ["-v", String(volume)] + rate + [file.path]
        return command("/usr/bin/afplay", arguments, input: .nullDevice)
    }

    private static func command(
        _ executable: String, _ arguments: [String], input: FileHandle
    ) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// One second per input byte is generous at ordinary speaking rates. The
    /// absolute bound still stops a wedged speech process.
    private static func timeLimit(_ text: String) -> Duration {
        .seconds(max(60, text.utf8.count))
    }

    /// Holds audio files, which are as private as the text they speak.
    private final class PrivateDirectory: Sendable {
        let url: URL
        private let cleanup: KilledProcessCleanup?

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-speech-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            cleanup = try? KilledProcessCleanup(deleting: url)
        }

        func delete() {
            try? FileManager.default.removeItem(at: url)
            cleanup?.dismiss()
        }
    }

    /// An unlinked, private file avoids pipe backpressure, SIGPIPE, argument
    /// size limits, and a named text file surviving an interrupted replay.
    static func inputFile(_ data: Data) throws -> FileHandle {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-speech-\(UUID().uuidString)").path
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard unlink(path) == 0 else {
            let code = errno
            try? input.close()
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        do {
            try input.write(contentsOf: data)
            try input.seek(toOffset: 0)
            return input
        } catch {
            try? input.close()
            throw error
        }
    }

    static func run(
        _ process: Process, timeout: Duration,
        onStarted: @escaping @Sendable () -> Void
    ) async throws {
        try Task.checkCancellation()
        let (exits, continuation) = AsyncStream<Int32>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        process.terminationHandler = { finished in
            continuation.yield(finished.terminationStatus)
            continuation.finish()
        }
        defer {
            process.terminationHandler = nil
            continuation.finish()
        }
        try await withTaskCancellationHandler {
            do {
                let cleanup = try await BlockingCall.run {
                    try process.run()
                    return try? KilledProcessCleanup(ending: process.processIdentifier)
                }
                defer { cleanup?.dismiss() }
                try Task.checkCancellation()
                // say has no public first-audio callback. This reports the
                // handoff to macOS, which owns speech startup and playback.
                onStarted()
                let status = try await terminationStatus(exits, timeout: timeout)
                guard status == 0 else {
                    try Task.checkCancellation()
                    throw VoiceNotificationError("macOS speech failed (exit status \(status))")
                }
            } catch {
                await stop(process)
                // It may have finished just as it was cancelled.
                if error is CancellationError, process.terminationStatus == 0 { return }
                throw error
            }
        } onCancel: {
            if process.isRunning { process.interrupt() }
        }
    }

    private static func stop(_ process: Process) async {
        guard process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
        _ = try? await BlockingCall.run { process.waitUntilExit() }
    }

    private static func terminationStatus(_ exits: AsyncStream<Int32>, timeout: Duration)
        async throws -> Int32
    {
        try await withThrowingTaskGroup(of: Int32.self) { group in
            group.addTask {
                for await status in exits { return status }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw VoiceNotificationError("macOS speech exceeded its time limit")
            }
            defer { group.cancelAll() }
            guard let status = try await group.next() else { throw CancellationError() }
            return status
        }
    }
}
