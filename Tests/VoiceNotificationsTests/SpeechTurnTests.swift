import Darwin
import Security
import Synchronization
import VoiceCore
import XCTest

@testable import VoiceNotifications

final class SpeechTurnTests: XCTestCase {
    func testAProgramInterruptedByTheMicrophoneSpeaksAgainFirst() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        let first = Program(path: path)
        let second = Program(path: path)
        let firstTask = first.speak()
        try await first.expect("start")
        let secondTask = second.speak()
        try await second.expect("waiting")

        scheduler.setMicrophoneOpen(true)
        try await first.expect("stop")
        scheduler.setMicrophoneOpen(false)
        try await first.expect("start")
        XCTAssertEqual(second.log, ["waiting"])

        first.finish()
        let outcome = try await firstTask.value
        XCTAssertEqual(outcome, .spoke)
        try await second.expect("start")
        second.finish()
        _ = try await secondTask.value
    }

    func testAProgramItsListenerPausedIsNotStartedOver() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        let paused = Program(path: path)
        let task = paused.speak()
        try await paused.expect("start")
        paused.fallSilent()
        scheduler.setMicrophoneOpen(true)
        scheduler.setMicrophoneOpen(false)
        let next = Program(path: path)
        let nextTask = next.speak()
        try await next.expect("waiting")
        paused.finish()
        _ = try await task.value
        XCTAssertEqual(paused.log, ["start"])
        try await next.expect("start")
        next.finish()
        _ = try await nextTask.value
    }

    func testAProgramTheListenerStoppedDoesNotSpeakAgain() async throws {
        for name in ["speaking", "paused by its listener", "ends without an error"] {
            let (path, scheduler, server) = try service()
            defer { withExtendedLifetime(server) {} }
            let program = Program(path: path, endsQuietly: name == "ends without an error")
            let task = program.speak()
            try await program.expect("start")
            if name == "paused by its listener" { program.fallSilent() }

            scheduler.stopSpeaking()

            let outcome = try await task.value
            XCTAssertEqual(outcome, .stopped, name)
            XCTAssertEqual(program.log, ["start", "stop"], name)
        }
    }

    func testAStopEndsProgramsOfOtherVersions() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        let older = try XCTUnwrap(NotificationSocket.connect(path))
        defer { close(older) }
        try NotificationSocket.send(
            NotificationRPCRequest.speechTurn(wait: true), to: older,
            until: .now.advanced(by: .seconds(5)))
        func next() throws -> SpeechTurnEvent? {
            try NotificationSocket.receive(
                SpeechTurnEvent.self, from: older, until: .now.advanced(by: .seconds(5)))
        }
        XCTAssertEqual(try next(), .start)
        scheduler.stopSpeaking()
        XCTAssertEqual(try next(), .stop(isFinal: true))
        XCTAssertEqual(try next(), .busy, "programs that do not know isFinal end at this")

        let fromOlderApp = try JSONDecoder().decode(
            SpeechTurnEvent.self, from: Data(#"{"stop":{}}"#.utf8))
        XCTAssertEqual(fromOlderApp, .stop())
    }

    func testAProgramStoppedAsADictationInterruptsItIsNotReportedAsSpoken() async throws {
        let path = try socketPath()
        let listener = try listen(at: path)
        defer { close(listener) }
        let program = Program(path: path, endsQuietly: true)
        let task = program.speak()
        let app = try await accept(from: listener)
        defer { close(app) }
        for event in [SpeechTurnEvent.start, .stop(isFinal: false), .stop(isFinal: true)] {
            try NotificationSocket.send(event, to: app, until: .now.advanced(by: .seconds(5)))
            if event == .start { try await program.expect("start") }
        }
        let outcome = try await task.value
        XCTAssertEqual(outcome, .stopped)
        XCTAssertEqual(program.log, ["start", "stop"])
    }

    func testTheNextMessageWaitsUntilAStoppedProgramIsSilent() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        let program = Program(path: path)
        let task = program.speak()
        try await program.expect("start")
        let logAtNextStart = Mutex<[String]>([])
        let isWaiting = expectation(description: "the next message waits")
        let next = Task {
            try await scheduler.speak(onWait: { isWaiting.fulfill() }) {
                logAtNextStart.withLock { $0 = program.log }
            }
        }
        await fulfillment(of: [isWaiting], timeout: 5)

        let stopTime = ContinuousClock.now
        scheduler.stopSpeaking()
        try await next.value
        XCTAssertEqual(logAtNextStart.withLock { $0 }, ["start", "stop"])
        XCTAssertLessThan(stopTime.duration(to: .now), .seconds(5), "it was not told to stop")
        _ = try await task.value
    }

    func testAProgramSpeaksByItselfWhenTheAppGoesAway() async throws {
        for isInterrupted in [false, true] {
            let path = try socketPath()
            let listener = try listen(at: path)
            let program = Program(path: path)
            let task = program.speak()
            let app = try await accept(from: listener)
            func tell(_ event: SpeechTurnEvent) throws {
                try NotificationSocket.send(event, to: app, until: .now.advanced(by: .seconds(5)))
            }
            try tell(.start)
            try await program.expect("start")
            if isInterrupted {
                try tell(.stop())
                try await program.expect("stop")
            }
            close(app)
            close(listener)
            if isInterrupted {
                try await program.expect("start")
            } else {
                try await Task.sleep(for: .milliseconds(200))
            }
            program.finish()
            let outcome = try await task.value
            XCTAssertEqual(outcome, .spoke)
            XCTAssertEqual(program.log, isInterrupted ? ["start", "stop", "start"] : ["start"])
        }
    }

    func testAProgramThatDisappearsGivesUpItsTurn() async throws {
        let (path, _, server) = try service()
        defer { withExtendedLifetime(server) {} }
        // A killed program closes its connection without finishing `body`.
        let killed = try XCTUnwrap(NotificationSocket.connect(path))
        try NotificationSocket.send(
            NotificationRPCRequest.speechTurn(wait: true), to: killed,
            until: .now.advanced(by: .seconds(5)))
        let answer = try NotificationSocket.receive(
            SpeechTurnEvent.self, from: killed, until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(answer, .start)
        let next = Program(path: path)
        let task = next.speak()
        try await next.expect("waiting")
        close(killed)
        try await next.expect("start")
        next.finish()
        _ = try await task.value
    }

    func testAProgramThatWillNotWaitIsSkippedOnlyForOtherSpeech() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        scheduler.setMicrophoneOpen(true)
        let speaker = Program(path: path)
        let task = speaker.speak(wait: false)
        try await speaker.expect("waiting")
        scheduler.setMicrophoneOpen(false)
        try await speaker.expect("start")

        let skipped = try await Program(path: path).speak(wait: false).value
        XCTAssertEqual(skipped, .busy)
        speaker.finish()
        _ = try await task.value
    }

    func testCancellingAWaitingProgramLeavesTheQueue() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        scheduler.setMicrophoneOpen(true)
        let cancelled = Program(path: path)
        let task = cancelled.speak()
        try await cancelled.expect("waiting")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        scheduler.setMicrophoneOpen(false)
        let next = Program(path: path)
        let nextTask = next.speak()
        try await next.expect("start")
        next.finish()
        _ = try await nextTask.value
    }

    func testWithoutTheAppTheProgramIsToldToSpeakByItself() async throws {
        let absent = try await Program(path: socketPath()).speak().value
        XCTAssertEqual(absent, .unavailable)
        // An app from before turns existed closes the connection unanswered.
        let path = try socketPath()
        let old = try NotificationServer(path: path, clientIdentity: identity()) { _ in
            NotificationRPCResponse()
        }
        defer { withExtendedLifetime(old) {} }
        let unanswered = try await Program(path: path).speak().value
        XCTAssertEqual(unanswered, .unavailable)
    }

    func testWaitingProgramsDoNotBlockNotifications() async throws {
        let (path, scheduler, server) = try service()
        defer { withExtendedLifetime(server) {} }
        scheduler.setMicrophoneOpen(true)
        let programs = (0..<16).map { _ in Program(path: path) }
        let tasks = programs.map { $0.speak() }
        for program in programs { try await program.expect("waiting") }
        let descriptor = try XCTUnwrap(NotificationSocket.connect(path))
        defer { close(descriptor) }
        let response = try NotificationClient.exchange(
            .post(NotificationMessage(title: "x", message: "x", group: "x")),
            descriptor: descriptor, authenticate: {})
        XCTAssertTrue(response.accepted)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.result }
    }

    func testSlowNotificationsDoNotKeepAProgramFromItsTurn() async throws {
        let path = try socketPath()
        let (isDelivered, deliver) = AsyncStream<Void>.makeStream()
        let delivering = Mutex(0)
        let server = try NotificationServer(
            path: path, clientIdentity: identity(), speechScheduler: SpeechScheduler(limit: 1)
        ) { _ in
            delivering.withLock { $0 += 1 }
            for await _ in isDelivered {}
            return NotificationRPCResponse()
        }
        defer { withExtendedLifetime(server) {} }
        let descriptors = try (0..<16).map { _ in try XCTUnwrap(NotificationSocket.connect(path)) }
        defer { for descriptor in descriptors { close(descriptor) } }
        for descriptor in descriptors {
            try NotificationSocket.send(
                NotificationRPCRequest.post(
                    NotificationMessage(title: "x", message: "x", group: "x")),
                to: descriptor, until: .now.advanced(by: .seconds(5)))
        }
        let program = Program(path: path)
        let task = program.speak()
        try await program.expect("start")
        program.finish()
        _ = try await task.value
        deliver.finish()
    }

    func testAPeerThatIsNotVoiceDoesNotDecideWhoSpeaks() async throws {
        let (path, _, server) = try service()
        defer { withExtendedLifetime(server) {} }
        var requirement: SecRequirement?
        XCTAssertEqual(
            SecRequirementCreateWithString(
                #"identifier "io.blacktop.Voice.impostor""# as CFString, [], &requirement),
            errSecSuccess)
        let stranger = try NotificationAppIdentity(requirement: XCTUnwrap(requirement))
        let outcome = try await SpeechTurn.take(
            at: path, appIdentity: stranger, wait: true, onWaiting: {},
            body: { XCTFail("the caller speaks by itself instead") })
        XCTAssertEqual(outcome, .unavailable)
    }

    private func listen(at path: String) throws -> Int32 {
        let descriptor = try NotificationSocket.make()
        let status = try NotificationSocket.address(path) { Darwin.bind(descriptor, $0, $1) }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(Darwin.listen(descriptor, 1), 0)
        return descriptor
    }

    private func accept(from listener: Int32) async throws -> Int32 {
        try await BlockingCall.run {
            try NotificationSocket.wait(
                listener, events: Int16(POLLIN), until: .now.advanced(by: .seconds(5)))
            let peer = Darwin.accept(listener, nil, nil)
            try NotificationSocket.prepare(peer)
            return peer
        }
    }

    private func service() throws -> (String, SpeechScheduler, NotificationServer) {
        let path = try socketPath()
        let scheduler = SpeechScheduler(limit: 16)
        let server = try NotificationServer(
            path: path, clientIdentity: identity(), speechScheduler: scheduler
        ) { _ in NotificationRPCResponse() }
        return (path, scheduler, server)
    }

    private func socketPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("rpc.sock").path
    }
}

/// The test process plays both sides, so each accepts only itself.
private func identity() throws -> NotificationAppIdentity {
    var own: SecCode?
    XCTAssertEqual(SecCodeCopySelf([], &own), errSecSuccess)
    var code: SecStaticCode?
    XCTAssertEqual(SecCodeCopyStaticCode(try XCTUnwrap(own), [], &code), errSecSuccess)
    var requirement: SecRequirement?
    XCTAssertEqual(
        SecCodeCopyDesignatedRequirement(try XCTUnwrap(code), [], &requirement), errSecSuccess)
    return try NotificationAppIdentity(requirement: XCTUnwrap(requirement))
}

private final class Program: Sendable {
    private let path: String
    private let endsQuietly: Bool
    private let events = Mutex<[String]>([])
    private let isFinished = Mutex(false)
    private let isSilent = Mutex(false)

    var log: [String] { events.withLock { $0 } }

    /// `endsQuietly` is for speech that returns normally when it is cancelled.
    init(path: String, endsQuietly: Bool = false) {
        self.path = path
        self.endsQuietly = endsQuietly
    }

    func speak(wait: Bool = true) -> Task<SpeechTurn.Outcome, any Error> {
        Task {
            try await SpeechTurn.take(
                at: path, appIdentity: identity(), wait: wait,
                onWaiting: { self.record("waiting") },
                onStop: { self.isSilent.withLock { $0 } },
                body: {
                    self.record("start")
                    while !self.isFinished.withLock({ $0 }) {
                        do { try await Task.sleep(for: .milliseconds(1)) } catch {
                            // Audio takes a moment to end, and nobody may go on before.
                            await Task { try? await Task.sleep(for: .milliseconds(20)) }.value
                            self.record("stop")
                            if self.endsQuietly { return }
                            throw error
                        }
                    }
                })
        }
    }

    func finish() { isFinished.withLock { $0 = true } }

    func fallSilent() { isSilent.withLock { $0 = true } }

    private func record(_ event: String) { events.withLock { $0.append(event) } }

    /// Waits until `event` is the latest thing the app said.
    func expect(_ event: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while events.withLock({ $0.last }) != event {
            guard ContinuousClock.now < deadline else {
                throw VoiceNotificationError("Expected \(event), found \(log)")
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}
