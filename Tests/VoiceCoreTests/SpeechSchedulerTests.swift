import Synchronization
import XCTest

@testable import VoiceCore

final class SpeechSchedulerTests: XCTestCase {
    func testMessagesAreSpokenOneAtATimeInOrder() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        let first = FakeMessage()
        let second = FakeMessage()
        let firstTask = first.speak(on: scheduler)
        try await first.expectAttempts(1)
        let secondTask = second.speak(on: scheduler)
        try await waitForWaiting(1, on: scheduler)
        XCTAssertEqual(second.attempts, 0)

        first.end()
        try await firstTask.value
        try await second.expectAttempts(1)
        second.end()
        try await secondTask.value
    }

    func testAnInterruptedMessageIsSpokenAgainBeforeTheOthers() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        let current = FakeMessage()
        let next = FakeMessage()
        let currentTask = current.speak(on: scheduler)
        try await current.expectAttempts(1)
        let nextTask = next.speak(on: scheduler)
        try await waitForWaiting(1, on: scheduler)

        scheduler.setMicrophoneOpen(true)
        try await waitForWaiting(2, on: scheduler)
        XCTAssertEqual(current.cancellations, 1)
        XCTAssertEqual(current.attempts, 1, "nothing may speak while the microphone is open")
        XCTAssertEqual(next.attempts, 0)

        scheduler.setMicrophoneOpen(false)
        try await current.expectAttempts(2)
        XCTAssertEqual(next.attempts, 0)
        current.end()
        try await currentTask.value
        try await next.expectAttempts(1)
        next.end()
        try await nextTask.value
    }

    func testAQuickTapOfTheHotkeyStillRestartsTheMessage() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        let message = FakeMessage()
        let task = message.speak(on: scheduler)
        try await message.expectAttempts(1)
        // The microphone closes before the message has finished stopping.
        scheduler.setMicrophoneOpen(true)
        scheduler.setMicrophoneOpen(false)
        try await message.expectAttempts(2)
        message.end()
        try await task.value
        XCTAssertEqual(message.cancellations, 1)
    }

    func testAStoppedMessageDoesNotComeBack() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        let current = FakeMessage()
        let next = FakeMessage()
        let currentTask = current.speak(on: scheduler)
        try await current.expectAttempts(1)
        let nextTask = next.speak(on: scheduler)
        try await waitForWaiting(1, on: scheduler)
        try await expectSpeaking(true, on: scheduler)

        scheduler.stopSpeaking()
        // A dictation that begins while it falls silent must not revive it.
        scheduler.setMicrophoneOpen(true)
        scheduler.setMicrophoneOpen(false)

        await assertStopped(currentTask)
        XCTAssertEqual(current.attempts, 1)
        try await next.expectAttempts(1)
        next.end()
        try await nextTask.value
        try await expectSpeaking(false, on: scheduler)
    }

    func testAMessageStoppedAsItIsInterruptedDoesNotComeBack() async throws {
        for _ in 0..<2_000 {
            let scheduler = SpeechScheduler(limit: 4)
            let attempts = Mutex(0)
            let started = AsyncStream<Void>.makeStream()
            let message = Task.detached {
                try await scheduler.speak {
                    attempts.withLock { $0 += 1 }
                    started.continuation.yield()
                    try await Task.sleep(for: .seconds(60))
                }
            }
            for await _ in started.stream.prefix(1) {}
            scheduler.setMicrophoneOpen(true)
            for _ in 0..<Int.random(in: 0...3) { await Task.yield() }
            scheduler.stopSpeaking()
            scheduler.setMicrophoneOpen(false)
            await assertStopped(message)
            XCTAssertEqual(attempts.withLock { $0 }, 1)
        }
    }

    func testAStoppedMessageDoesNotCountAsSpoken() async throws {
        let scheduler = SpeechScheduler(limit: 4)
        let message = Task {
            try await scheduler.speak { try? await Task.sleep(for: .seconds(60)) }
        }
        try await expectSpeaking(true, on: scheduler)
        scheduler.stopSpeaking()
        await assertStopped(message)
    }

    func testAnInterruptedMessageCanStillBeCancelled() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        let message = FakeMessage()
        let task = message.speak(on: scheduler)
        try await message.expectAttempts(1)
        scheduler.setMicrophoneOpen(true)
        try await waitForWaiting(1, on: scheduler)
        task.cancel()
        await assertCancelled(task)
        scheduler.setMicrophoneOpen(false)

        let next = FakeMessage()
        let nextTask = next.speak(on: scheduler)
        try await next.expectAttempts(1)
        XCTAssertEqual(message.attempts, 1)
        nextTask.cancel()
        await assertCancelled(nextTask)
    }

    func testCancellingAWaitingMessageLeavesTheOthersInPlace() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        scheduler.setMicrophoneOpen(true)
        let abandoned = FakeMessage()
        let kept = FakeMessage()
        let abandonedTask = abandoned.speak(on: scheduler)
        try await waitForWaiting(1, on: scheduler)
        let keptTask = kept.speak(on: scheduler)
        try await waitForWaiting(2, on: scheduler)

        abandonedTask.cancel()
        await assertCancelled(abandonedTask)
        scheduler.setMicrophoneOpen(false)
        try await kept.expectAttempts(1)
        XCTAssertEqual(abandoned.attempts, 0)
        kept.end()
        try await keptTask.value
    }

    func testAFailedMessageGivesUpItsTurn() async throws {
        let scheduler = SpeechScheduler(limit: 8)
        do {
            try await scheduler.speak { throw TestFailure() }
            XCTFail("Expected the failure to reach the caller")
        } catch is TestFailure {}
        let next = FakeMessage()
        let task = next.speak(on: scheduler)
        try await next.expectAttempts(1)
        next.end()
        try await task.value
    }

    func testAFullQueueRefusesNewMessagesButNotAnInterruptedOne() async throws {
        let scheduler = SpeechScheduler(limit: 1)
        let current = FakeMessage()
        let currentTask = current.speak(on: scheduler)
        try await current.expectAttempts(1)
        let waiting = FakeMessage()
        let waitingTask = waiting.speak(on: scheduler)
        try await waitForWaiting(1, on: scheduler)
        do {
            try await scheduler.speak {}
            XCTFail("Expected a full queue to refuse the message")
        } catch {
            XCTAssertEqual(error as? SpeechSchedulerError, .full(limit: 1))
        }
        scheduler.setMicrophoneOpen(true)
        try await waitForWaiting(2, on: scheduler)
        for task in [currentTask, waitingTask] {
            task.cancel()
            await assertCancelled(task)
        }
    }

    func testCancellingAMessageAsItsTurnComesDoesNotLockUp() async throws {
        let finished = expectation(description: "every cancelled message returned")
        Task.detached {
            for _ in 0..<2_000 {
                let scheduler = SpeechScheduler(limit: 4)
                scheduler.setMicrophoneOpen(true)
                let message = Task.detached {
                    try await scheduler.speak { try await Task.sleep(for: .seconds(60)) }
                }
                while scheduler.waitingCount == 0 { await Task.yield() }
                async let closed: Void = Task.detached { scheduler.setMicrophoneOpen(false) }.value
                message.cancel()
                await closed
                _ = await message.result
            }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 30)
    }

    func testAMessageWhoseTurnComesAsTheMicrophoneOpensStaysSilent() async throws {
        let startedTooLate = Mutex(0)
        for _ in 0..<2_000 {
            let scheduler = SpeechScheduler(limit: 4)
            let isOpen = Mutex(false)
            let message = Task.detached {
                try await scheduler.speak {
                    if isOpen.withLock({ $0 }), !Task.isCancelled {
                        startedTooLate.withLock { $0 += 1 }
                    }
                    try await Task.sleep(for: .seconds(60))
                }
            }
            for _ in 0..<Int.random(in: 0...3) { await Task.yield() }
            scheduler.setMicrophoneOpen(true)
            isOpen.withLock { $0 = true }
            while scheduler.waitingCount == 0 { await Task.yield() }
            message.cancel()
            _ = await message.result
        }
        XCTAssertEqual(startedTooLate.withLock { $0 }, 0)
    }

    func testStoppingVoicesOwnSpeechLeavesOtherMessagesAlone() async throws {
        let scheduler = SpeechScheduler(limit: 4)
        let agent = FakeMessage()
        let agentTask = agent.speak(on: scheduler)
        try await agent.expectAttempts(1)
        let planning = ScheduledSpeechOutput(engine: SilentEngine(), scheduler: scheduler)
        let answer = Task { try await planning.speak("answer", voiceIdentifier: nil) }
        try await waitForWaiting(1, on: scheduler)
        await planning.stopImmediately()
        await assertCancelled(answer)
        XCTAssertEqual(agent.cancellations, 0)
        agent.end()
        try await agentTask.value
    }

    /// Reads until the scheduler reports this, which is what the menu shows.
    private func expectSpeaking(_ expected: Bool, on scheduler: SpeechScheduler) async throws {
        let reader = Task { await scheduler.isSpeaking.first { $0 == expected } }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            reader.cancel()
        }
        defer { timeout.cancel() }
        let reported = await reader.value
        XCTAssertEqual(reported, expected)
    }

    private func waitForWaiting(_ count: Int, on scheduler: SpeechScheduler) async throws {
        try await expect("\(count) waiting") { scheduler.waitingCount == count }
    }

    private func assertStopped(_ task: Task<Void, any Error>) async {
        do {
            try await task.value
            XCTFail("Expected the message to be stopped")
        } catch {
            XCTAssertEqual(error as? SpeechSchedulerError, .stopped)
        }
    }

    private func assertCancelled(_ task: Task<Void, any Error>) async {
        do {
            try await task.value
            XCTFail("Expected the message to be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}

private struct TestFailure: Error {}

private struct TimedOut: Error { let waitingFor: String }

private struct SilentEngine: SpeechOutputting {
    func speak(_: String, voiceIdentifier _: String?) async throws {}
    func stopImmediately() async {}
}

private func expect(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut(waitingFor: what) }
        try await Task.sleep(for: .milliseconds(1))
    }
}

private final class FakeMessage: Sendable {
    private struct State {
        var attempts = 0
        var cancellations = 0
        var hasEnded = false
    }

    private let state = Mutex(State())

    var attempts: Int { state.withLock { $0.attempts } }
    var cancellations: Int { state.withLock { $0.cancellations } }

    func speak(on scheduler: SpeechScheduler) -> Task<Void, any Error> {
        Task {
            try await scheduler.speak {
                self.state.withLock { $0.attempts += 1 }
                do {
                    while !self.state.withLock({ $0.hasEnded }) {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                } catch {
                    self.state.withLock { $0.cancellations += 1 }
                    throw error
                }
            }
        }
    }

    func expectAttempts(_ count: Int) async throws {
        try await expect("\(count) attempts") { attempts == count }
    }

    func end() { state.withLock { $0.hasEnded = true } }
}
