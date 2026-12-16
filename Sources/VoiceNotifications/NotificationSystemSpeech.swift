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
        _ text: String, volume: Double, speed: Double,
        onStarted: @escaping @Sendable () -> Void
    ) async throws {
        guard volume < 1 || speed != 1 else {
            try await NotificationSpeechReplay.speak(text, onStarted: onStarted) { chunk, started in
                try await say(chunk, onStarted: started)
            }
            return
        }
        try await speakRendered(
            text, onStarted: onStarted,
            render: { section in try await say(section.text, to: section.file) },
            play: { section, started in
                let process = playCommand(section.file, volume: volume, speed: speed)
                try await run(process, timeout: timeLimit(section.text), onStarted: started)
            })
    }

    /// Without `file`, say plays the text itself; with it, say only renders.
    private static func say(
        _ text: String, to file: URL? = nil, onStarted: @escaping @Sendable () -> Void = {}
    ) async throws {
        let input = try await BlockingCall.run { try inputFile(Data(text.utf8)) }
        defer { try? input.close() }
        let process = sayCommand(input: input, output: file)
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
        let directory = try await BlockingCall.run { try privateDirectory() }
        defer { try? FileManager.default.removeItem(at: directory) }
        var limit = firstRenderedSectionBytes
        var count = 0
        func nextSection() -> RenderedSection? {
            guard let chunk = chunks.nextSpoken(maximumBytes: limit) else { return nil }
            limit = min(limit * 2, NotificationSpeechChunks.maximumBytes)
            count += 1
            return RenderedSection(
                text: chunk, file: directory.appendingPathComponent("\(count).aiff"))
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
        try Task.checkCancellation()
    }

    private static func renderIfPresent(
        _ section: RenderedSection?, _ render: @Sendable (RenderedSection) async throws -> Void
    ) async throws {
        if let section { try await render(section) }
    }

    static func sayCommand(input: FileHandle, output: URL?) -> Process {
        let arguments = (output.map { ["-o", $0.path] } ?? []) + ["-f", "-"]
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

    /// Rendered audio is as private as the text it speaks.
    static func privateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-speech-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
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
                try await BlockingCall.run { try process.run() }
                try Task.checkCancellation()
                // say has no public first-audio callback. This reports the
                // handoff to macOS, which owns speech startup and playback.
                onStarted()
                let status = try await terminationStatus(exits, timeout: timeout)
                try Task.checkCancellation()
                guard status == 0 else {
                    throw VoiceNotificationError("macOS speech failed (exit status \(status))")
                }
            } catch {
                await stop(process)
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
