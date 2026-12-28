import AVFAudio
import Darwin
import Foundation
import Synchronization
import XCTest

@testable import VoiceNotifications

final class NotificationSystemSpeechTests: XCTestCase {
    func testSystemDefaultsAndFullPrivateInput() throws {
        let data = Data(String(repeating: "Full text 🦉.\n", count: 20_000).utf8)
        let input = try NotificationSystemSpeech.inputFile(data)
        defer { try? input.close() }
        var info = stat()
        XCTAssertEqual(fstat(input.fileDescriptor, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_nlink, 0)
        let command = NotificationSystemSpeech.sayCommand(input: input, output: nil)
        let named = NotificationSystemSpeech.sayCommand(
            input: input, voice: "Samantha", output: nil)
        XCTAssertEqual(named.arguments, ["-v", "Samantha", "-f", "-"])
        XCTAssertEqual(command.executableURL?.path, "/usr/bin/say")
        XCTAssertEqual(command.arguments, ["-f", "-"])
        let stdin = try XCTUnwrap(command.standardInput as? FileHandle)
        XCTAssertEqual(try stdin.readToEnd(), data)
        let file = URL(fileURLWithPath: "/private/tmp/voice-speech-test/1.aiff")
        let render = NotificationSystemSpeech.sayCommand(input: input, output: file)
        XCTAssertEqual(render.arguments, ["-o", file.path, "-f", "-"])
    }

    func testRenderedSectionsPlayThroughAfplayAtTheChosenLevelAndSpeed() {
        let file = URL(fileURLWithPath: "/private/tmp/voice-speech-test/1.aiff")
        let quieter = NotificationSystemSpeech.playCommand(file, volume: 0.45, speed: 1)
        XCTAssertEqual(quieter.executableURL?.path, "/usr/bin/afplay")
        XCTAssertEqual(quieter.arguments, ["-v", "0.45", file.path])
        let faster = NotificationSystemSpeech.playCommand(file, volume: 1, speed: 1.5)
        XCTAssertEqual(faster.arguments, ["-v", "1.0", "-r", "1.5", "-q", "1", file.path])
    }

    func testRenderedReplayRendersAheadInGrowingSectionsAndCleansUp() async throws {
        let text = (1...40).map { "Sentence number \($0) is here. " }.joined()
        let rendered = Mutex<[String]>([])
        let played = Mutex<[String]>([])
        let starts = Mutex(0)
        let directory = Mutex<URL?>(nil)
        try await NotificationSystemSpeech.speakRendered(
            text, onStarted: { starts.withLock { $0 += 1 } },
            render: { section in
                let folder = section.file.deletingLastPathComponent()
                directory.withLock { $0 = folder }
                let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
                XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
                try Data(section.text.utf8).write(to: section.file)
                rendered.withLock { $0.append(section.text) }
            },
            play: { section, started in
                started()
                let spoken = try String(contentsOf: section.file, encoding: .utf8)
                let (index, finished) = played.withLock { played in
                    played.append(spoken)
                    return (played.count, played.joined() == text)
                }
                let previous = section.file.deletingLastPathComponent()
                    .appendingPathComponent("\(index - 1).aiff")
                XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
                guard !finished else { return }
                let renderedAhead = try await Self.waitUntil {
                    rendered.withLock { $0.count } > index
                }
                XCTAssertTrue(renderedAhead, "section \(index + 1) waited for playback")
            })
        let sections = rendered.withLock { $0 }
        XCTAssertGreaterThanOrEqual(sections.count, 4)
        XCTAssertEqual(sections.joined(), text)
        XCTAssertEqual(played.withLock { $0 }, sections)
        for (index, section) in sections.enumerated() {
            let limit = min(NotificationSystemSpeech.firstRenderedSectionBytes << index, 1024)
            XCTAssertLessThanOrEqual(section.utf8.count, limit, "section \(index + 1)")
        }
        XCTAssertEqual(starts.withLock { $0 }, 1)
        let folder = try XCTUnwrap(directory.withLock { $0 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testCancellingRenderedReplayStopsTheRenderAheadAndRemovesFiles() async throws {
        let directory = Mutex<URL?>(nil)
        let renders = Mutex(0)
        let playing = expectation(description: "first section playing")
        let renderAheadCancelled = expectation(description: "render-ahead cancelled")
        let task = Task {
            try await NotificationSystemSpeech.speakRendered(
                String(repeating: "word ", count: 400), onStarted: {},
                render: { section in
                    directory.withLock { $0 = section.file.deletingLastPathComponent() }
                    let count = renders.withLock {
                        $0 += 1
                        return $0
                    }
                    try Data(section.text.utf8).write(to: section.file)
                    guard count > 1 else { return }
                    do {
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        renderAheadCancelled.fulfill()
                        throw error
                    }
                },
                play: { _, _ in
                    playing.fulfill()
                    try await Task.sleep(for: .seconds(30))
                })
        }
        await fulfillment(of: [playing], timeout: 2)
        task.cancel()
        do {
            try await task.value
            XCTFail("cancelled replay completed normally")
        } catch is CancellationError {
        }
        await fulfillment(of: [renderAheadCancelled], timeout: 2)
        XCTAssertEqual(renders.withLock { $0 }, 2)
        let folder = try XCTUnwrap(directory.withLock { $0 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testARecordingOutlivesTheFileItCameFrom() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = folder.appendingPathComponent("clip.wav")
        XCTAssertThrowsError(try NotificationSystemSpeech.Recording(copying: original))
        try Data("not audio".utf8).write(to: original)
        XCTAssertThrowsError(try NotificationSystemSpeech.Recording(copying: original))

        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
        buffer.frameLength = 4_000
        try AVAudioFile(forWriting: original, settings: format.settings).write(from: buffer)
        var recording: NotificationSystemSpeech.Recording? = try .init(copying: original)
        let copy = try XCTUnwrap(recording?.file)
        XCTAssertEqual(recording?.duration, .seconds(0.5))
        try FileManager.default.removeItem(at: original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        recording = nil
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
    }

    func testARecordingCanComeFromAnotherProgramsOutput() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_000))
        buffer.frameLength = 4_000
        let original = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(UUID().uuidString).wav")
        try AVAudioFile(forWriting: original, settings: format.settings).write(from: buffer)
        // Nothing but the open file is left, as when the program has exited.
        let input = try FileHandle(forReadingFrom: original)
        try FileManager.default.removeItem(at: original)
        XCTAssertEqual(
            try NotificationSystemSpeech.Recording(reading: input).duration, .seconds(0.5))
        XCTAssertThrowsError(try NotificationSystemSpeech.Recording(reading: .nullDevice))
    }

    func testAKilledProgramLeavesNoPlayerOrFilesBehind() async throws {
        for isDismissed in [false, true] {
            let player = process("/bin/sleep", ["30"])
            try player.run()
            defer { player.terminate() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "it's private \(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            // Being killed closes the pipes without dismissing anything.
            var cleanups = [
                try KilledProcessCleanup(ending: player.processIdentifier),
                try KilledProcessCleanup(deleting: folder),
            ]
            if isDismissed {
                for cleanup in cleanups { cleanup.dismiss() }
            }
            cleanups.removeAll()
            func isCleanedUp() -> Bool {
                !player.isRunning && !FileManager.default.fileExists(atPath: folder.path)
            }
            for _ in 0..<(isDismissed ? 50 : 1_000) where !isCleanedUp() {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(player.isRunning, isDismissed)
            XCTAssertEqual(FileManager.default.fileExists(atPath: folder.path), isDismissed)
        }
    }

    func testInputIsValidatedBeforeLaunchingSpeech() async {
        let invalid = ["", "embedded\0null", String(repeating: "a", count: 8 * 1024 * 1024 + 1)]
        for text in invalid {
            for (volume, speed) in [(1.0, 1.0), (0.5, 1.0), (1.0, 1.5)] {
                do {
                    try await NotificationSystemSpeech.speak(text, volume: volume, speed: speed) {
                        XCTFail("invalid input launched speech")
                    }
                    XCTFail("invalid input was accepted at volume \(volume), speed \(speed)")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("invalid or exceed 8 MiB"))
                }
            }
        }
    }

    func testProcessExitAndLaunchErrors() async throws {
        let started = expectation(description: "process started")
        try await NotificationSystemSpeech.run(
            process("/usr/bin/true"), timeout: .seconds(2), onStarted: { started.fulfill() })
        await fulfillment(of: [started], timeout: 2)
        do {
            try await NotificationSystemSpeech.run(
                process("/usr/bin/false"), timeout: .seconds(2), onStarted: {})
            XCTFail("nonzero exit was accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("exit status 1"))
        }
        do {
            try await NotificationSystemSpeech.run(
                process("/nonexistent/voice-speech-test"), timeout: .seconds(2),
                onStarted: { XCTFail("missing executable was reported as started") })
            XCTFail("missing executable was accepted")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
        }
    }

    func testTimeoutAndCancellationStopTheOwnedProcess() async throws {
        let timedOut = process("/bin/sleep", ["30"])
        do {
            try await NotificationSystemSpeech.run(
                timedOut, timeout: .milliseconds(50), onStarted: {})
            XCTFail("timeout was ignored")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("time limit"))
        }
        XCTAssertFalse(timedOut.isRunning)
        XCTAssertNotEqual(timedOut.terminationStatus, 0)

        let cancelled = process("/bin/sleep", ["30"])
        let started = expectation(description: "cancellable process started")
        let task = Task {
            try await NotificationSystemSpeech.run(
                cancelled, timeout: .seconds(5), onStarted: { started.fulfill() })
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            try await task.value
            XCTFail("cancellation was ignored")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected cancellation error: \(error)")
        }
        XCTAssertFalse(cancelled.isRunning)
        XCTAssertNotEqual(cancelled.terminationStatus, 0)
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async throws -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private func process(_ executable: String, _ arguments: [String] = []) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }
}
