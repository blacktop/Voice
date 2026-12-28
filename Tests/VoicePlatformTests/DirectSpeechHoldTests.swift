import Darwin
import XCTest

@testable import VoicePlatform

final class DirectSpeechHoldTests: XCTestCase {
    func testCommandsStopWhileTheMicrophoneIsOpen() async throws {
        let command = try standIn()
        let pid = command.processIdentifier
        let hold = DirectSpeechHold { [pid] }
        hold.setMicrophoneOpen(true)
        try await expectStopped(true, pid)
        hold.setMicrophoneOpen(false)
        try await expectStopped(false, pid)
    }

    func testALateReleaseFromTheLastDictationDoesNotEndThisHold() async throws {
        let command = try standIn()
        let pid = command.processIdentifier
        let hold = DirectSpeechHold { [pid] }
        hold.setMicrophoneOpen(true)
        try await expectStopped(true, pid)
        kill(pid, SIGCONT)
        try await expectStopped(false, pid)
        try await expectStopped(true, pid)
        hold.setMicrophoneOpen(false)
        try await expectStopped(false, pid)
    }

    func testAQuickTapNeverLeavesACommandStopped() async throws {
        let command = try standIn()
        let pid = command.processIdentifier
        let hold = DirectSpeechHold { [pid] }
        for _ in 0..<20 {
            hold.setMicrophoneOpen(true)
            hold.setMicrophoneOpen(false)
        }
        // Long enough for a helper that started late to have finished.
        try await Task.sleep(for: .milliseconds(500))
        try await expectStopped(false, pid)
    }

    private func standIn() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        addTeardownBlock { kill(process.processIdentifier, SIGKILL) }
        return process
    }

    private func expectStopped(_ isStopped: Bool, _ pid: pid_t) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (DirectSpeechHold.info(about: pid)?.pbi_status == UInt32(SSTOP)) != isStopped {
            guard ContinuousClock.now < deadline else {
                return XCTFail(
                    isStopped ? "The command kept running" : "The command stayed stopped")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
