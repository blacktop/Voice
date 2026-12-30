import ApplicationServices
import CryptoKit
import Foundation
import Security
import Synchronization
import VoiceCore
import XCTest

@testable import VoicePlatform

final class VoiceSessionTests: XCTestCase {
    func testFailedAgentStartupDisconnectsTransport() async {
        let transport = TestAgentTransport(failSessionStart: true)
        let session = makeSession()

        do {
            try await session.connectPlanning(
                transport: transport,
                configuration: configuration
            )
            XCTFail("Expected session startup to fail")
        } catch {
            // Expected.
        }

        let disconnectCount = await transport.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
    }

    func testPlanningConfigurationIsExposedAppliedAndCleared() async throws {
        let initialOption = AgentSessionConfigurationOption(
            id: "model",
            name: "Model",
            category: "model",
            kind: .select,
            currentValue: .string("sonnet"),
            choices: [
                AgentSessionConfigurationChoice(value: "sonnet", name: "Sonnet"),
                AgentSessionConfigurationChoice(value: "opus", name: "Opus"),
            ]
        )
        let transport = TestAgentTransport(configurationOptions: [initialOption])
        let session = makeSession()

        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )

        let initialOptions = await session.currentPlanningConfigurationOptions()
        XCTAssertEqual(initialOptions.first?.currentValue, .string("sonnet"))

        let updatedOptions = try await session.setPlanningConfiguration(
            id: "model",
            value: .string("opus")
        )
        XCTAssertEqual(updatedOptions.first?.currentValue, .string("opus"))
        let transportOptions = await transport.configurationOptions
        XCTAssertEqual(transportOptions.first?.currentValue, .string("opus"))

        await session.disconnectPlanning()
        let disconnectedOptions = await session.currentPlanningConfigurationOptions()
        XCTAssertTrue(disconnectedOptions.isEmpty)
    }

    func testPlanningResponseIsSpokenWhenEncryptedHistoryFails() async throws {
        let recognizer = TestSpeechRecognizer(text: "plan the parser")
        let speechOutput = TestSpeechOutput()
        let transport = TestAgentTransport(response: "Start with a failing parser test.")
        let history = EncryptedHistoryStore(
            storageURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("voicehistory"),
            keyProvider: FailingHistoryKeyProvider(),
            isEnabled: true
        )
        let session = makeSession(
            recognizer: recognizer,
            speechOutput: speechOutput,
            historyStore: history
        )

        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        await session.endCapture()

        let prompts = await transport.prompts
        let spoken = await speechOutput.spoken
        XCTAssertEqual(prompts, ["Plan the parser."])
        XCTAssertEqual(spoken, ["Start with a failing parser test."])
    }

    func testStopSpeakingKeepsPlanningAgentConnected() async throws {
        let recognizer = TestSpeechRecognizer(text: "plan the parser")
        let speechOutput = BlockingSpeechOutput()
        let transport = TestAgentTransport(response: "A deliberately long spoken response.")
        let session = makeSession(
            recognizer: recognizer,
            speechOutput: speechOutput
        )
        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        let finishingTurn = Task {
            await session.endCapture()
        }
        await speechOutput.waitUntilSpeaking()

        let stopped = await session.stopSpeaking()
        await finishingTurn.value
        let stoppedAgain = await session.stopSpeaking()
        let interruptionCount = await speechOutput.interruptionCount
        let agentInterruptionCount = await transport.interruptionCount
        let disconnectCount = await transport.disconnectCount

        XCTAssertTrue(stopped)
        XCTAssertFalse(stoppedAgain)
        XCTAssertEqual(interruptionCount, 1)
        XCTAssertEqual(agentInterruptionCount, 0)
        XCTAssertEqual(disconnectCount, 0)
    }

    func testDisconnectDuringPlanningCaptureCancelsSpeechAndAgent() async throws {
        let recognizer = TestSpeechRecognizer(text: "keep listening")
        let transport = TestAgentTransport(response: "Unused")
        let session = makeSession(recognizer: recognizer)

        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        await session.disconnectPlanning()

        let recognitionCancellations = await recognizer.cancelCount
        let agentDisconnects = await transport.disconnectCount
        XCTAssertEqual(recognitionCancellations, 1)
        XCTAssertEqual(agentDisconnects, 1)
    }

    func testUnexpectedPlanningDisconnectTearsDownCaptureAndSpeech() async throws {
        let recognizer = TestSpeechRecognizer(text: "keep listening")
        let speechOutput = TestSpeechOutput()
        let transport = TestAgentTransport(response: "Unused")
        let session = makeSession(
            recognizer: recognizer,
            speechOutput: speechOutput
        )
        let disconnects = AsyncStream<String>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        await session.setPlanningDisconnectHandler { reason in
            disconnects.continuation.yield(reason)
        }

        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        let stopsBeforeDisconnect = await speechOutput.stopCount

        await transport.simulateUnexpectedDisconnect(reason: "agent exited")
        var observedReason: String?
        for await reason in disconnects.stream.prefix(1) {
            observedReason = reason
        }

        let recognitionCancellations = await recognizer.cancelCount
        let stopsAfterDisconnect = await speechOutput.stopCount
        XCTAssertEqual(observedReason, "agent exited")
        XCTAssertEqual(recognitionCancellations, 1)
        XCTAssertEqual(stopsAfterDisconnect, stopsBeforeDisconnect + 1)
    }

    func testUnexpectedPlanningDisconnectStopsActivePlayback() async throws {
        let recognizer = TestSpeechRecognizer(text: "plan the parser")
        let speechOutput = BlockingSpeechOutput()
        let transport = TestAgentTransport(response: "A deliberately long response.")
        let session = makeSession(
            recognizer: recognizer,
            speechOutput: speechOutput
        )
        let disconnects = AsyncStream<String>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        await session.setPlanningDisconnectHandler { reason in
            disconnects.continuation.yield(reason)
        }
        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        let finishingTurn = Task {
            await session.endCapture()
        }
        await speechOutput.waitUntilSpeaking()

        await transport.simulateUnexpectedDisconnect(reason: "agent exited")
        for await _ in disconnects.stream.prefix(1) {}
        await finishingTurn.value

        let recognitionCancellations = await recognizer.cancelCount
        let playbackInterruptions = await speechOutput.interruptionCount
        XCTAssertEqual(recognitionCancellations, 1)
        XCTAssertEqual(playbackInterruptions, 1)
    }

    func testStaleUnexpectedDisconnectCannotInvalidateReconnection() async throws {
        let recognizer = BlockingFirstCancelRecognizer(text: "new connection turn")
        let speechOutput = BlockingSpeechOutput()
        let oldTransport = TestAgentTransport(response: "Old response")
        let newTransport = TestAgentTransport(response: "New response")
        let session = makeSession(
            recognizer: recognizer,
            speechOutput: speechOutput
        )
        let staleCallback = expectation(description: "stale disconnect callback")
        staleCallback.isInverted = true
        await session.setPlanningDisconnectHandler { _ in
            staleCallback.fulfill()
        }

        try await session.connectPlanning(
            transport: oldTransport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        await oldTransport.simulateUnexpectedDisconnect(reason: "old agent exited")
        await recognizer.waitUntilFirstCancellationStarts()

        await session.disconnectPlanning()
        try await session.connectPlanning(
            transport: newTransport,
            configuration: configuration
        )
        await session.beginPlanningTurn()
        let finishingTurn = Task {
            await session.endCapture()
        }
        await speechOutput.waitUntilSpeaking()

        await recognizer.finishFirstCancellation()
        for _ in 0..<100 {
            await Task.yield()
        }
        let stalePlaybackInterruptions = await speechOutput.interruptionCount
        let stoppedNewPlayback = await session.stopSpeaking()
        await finishingTurn.value

        let newPrompts = await newTransport.prompts
        XCTAssertEqual(newPrompts, ["New connection turn."])
        XCTAssertEqual(stalePlaybackInterruptions, 0)
        XCTAssertTrue(stoppedNewPlayback)
        await fulfillment(of: [staleCallback], timeout: 0.05)
    }

    func testStaleHotkeyPressCannotStartAfterNewerRelease() async throws {
        let recognizer = TestSpeechRecognizer(text: "must not start")
        let transport = TestAgentTransport(response: "Unused")
        let session = makeSession(recognizer: recognizer)
        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )

        await session.handleHotkeyRelease(eventID: 2)
        await session.handleHotkeyPress(
            eventID: 1,
            mode: .conservative,
            planning: true
        )

        let prepareCount = await recognizer.prepareCount
        XCTAssertEqual(prepareCount, 0)
    }

    func testStaleHistoryToggleCannotOverrideNewerChoice() async {
        let history = EncryptedHistoryStore(
            storageURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
        )
        let session = makeSession(historyStore: history)

        await session.setHistoryEnabled(false, eventID: 2)
        await session.setHistoryEnabled(true, eventID: 1)

        let enabled = await history.isEnabled
        XCTAssertFalse(enabled)
    }

    func testCancelledStartDoesNotStrandTheSessionInPreparing() async throws {
        let recognizer = CancellingStartRecognizer()
        let transport = TestAgentTransport(response: "Unused")
        let session = makeSession(recognizer: recognizer)
        try await session.connectPlanning(
            transport: transport,
            configuration: configuration
        )

        await session.beginPlanningTurn()
        await session.beginPlanningTurn()

        let prepareCount = await recognizer.prepareCount
        XCTAssertEqual(prepareCount, 2)
    }

    /// The microphone takes a moment to open. What it hears once the key is up is not for
    /// Voice, whether the recognizer notices the cancellation or returns with audio.
    func testReleasingBeforeTheMicrophoneIsOpenRecordsNothing() async throws {
        for honorsCancellation in [true, false] {
            let recognizer = OpeningRecognizer(honorsCancellation: honorsCancellation)
            let transport = TestAgentTransport(response: "Unused")
            let ended = expectation(description: "the turn ends")
            let session = makeSession(
                recognizer: recognizer,
                onPresentation: { presentation in
                    if presentation.message.contains("not ready yet") { ended.fulfill() }
                })
            try await session.connectPlanning(
                transport: transport, configuration: configuration)

            await session.handleHotkeyPress(eventID: 1, mode: .conservative, planning: true)
            await recognizer.opening.wait()
            await session.handleHotkeyRelease(eventID: 2)
            await recognizer.cancelled.wait()
            await recognizer.deliverAudio.open()
            await fulfillment(of: [ended], timeout: 3)

            // Throws if something left behind blocks the next recording.
            _ = try await session.reserveExternalCapture()
            let prompts = await transport.prompts
            XCTAssertEqual(prompts, [])
        }
    }

    func testAPressRightAfterAReleaseStartsOnceTheMicrophoneHasClosed() async throws {
        for isStillHeld in [true, false] {
            let recognizer = OpeningRecognizer(honorsCancellation: true)
            let phases = AsyncStream<VoiceSessionPhase>.makeStream()
            let session = makeSession(
                recognizer: recognizer, injector: TypingTargetInjector(duration: .zero),
                onPresentation: { phases.continuation.yield($0.phase) })
            await session.handleHotkeyPress(eventID: 1, mode: .conservative, planning: false)
            await recognizer.opening.wait()
            await session.handleHotkeyRelease(eventID: 2)
            await recognizer.cancelled.wait()

            await session.handleHotkeyPress(eventID: 3, mode: .conservative, planning: false)
            if !isStillHeld { await session.handleHotkeyRelease(eventID: 4) }
            await recognizer.deliverAudio.open()

            if isStillHeld {
                let started = await phases.stream.first { $0 == .listening }
                XCTAssertNotNil(started)
            } else {
                _ = await phases.stream.first { $0 == .idle }
                try await Task.sleep(for: .milliseconds(200))
            }
            let recordings = await recognizer.startCount
            XCTAssertEqual(recordings, isStillHeld ? 2 : 1)
        }
    }

    func testAPressWhileTextIsBeingTypedStartsAfterwards() async throws {
        let injector = TypingTargetInjector(duration: .milliseconds(100))
        let phases = AsyncStream<VoiceSessionPhase>.makeStream()
        let session = makeSession(
            injector: injector, onPresentation: { phases.continuation.yield($0.phase) })
        await session.handleHotkeyPress(eventID: 1, mode: .conservative, planning: false)
        _ = await phases.stream.first { $0 == .listening }
        await session.handleHotkeyRelease(eventID: 2)
        await injector.typingStarted.wait()

        await session.handleHotkeyPress(eventID: 3, mode: .conservative, planning: false)

        let started = await phases.stream.drop { $0 != .inserting }.first { $0 == .listening }
        XCTAssertNotNil(started)
        let inserted = await injector.inserted
        XCTAssertEqual(inserted, "Unused.", "the first dictation must finish first")
    }

    func testIdleRecognizerCanBeUnloadedAndPreparedAgain() async {
        let recognizer = TestSpeechRecognizer(text: "ready again")
        let session = makeSession(recognizer: recognizer)

        let unloaded = await session.unloadRecognizerIfIdle()
        await session.prewarm()

        let shutdownCount = await recognizer.shutdownCount
        let prepareCount = await recognizer.prepareCount
        XCTAssertTrue(unloaded)
        XCTAssertEqual(shutdownCount, 1)
        XCTAssertEqual(prepareCount, 1)
    }

    func testPreparationWaitsForInFlightIdleUnload() async {
        let recognizer = BlockingShutdownRecognizer()
        let session = makeSession(recognizer: recognizer)

        let unload = Task { await session.unloadRecognizerIfIdle() }
        await recognizer.waitUntilShutdownStarts()
        let prewarm = Task { await session.prewarm() }
        await Task.yield()

        let prepareCountDuringUnload = await recognizer.prepareCount
        XCTAssertEqual(prepareCountDuringUnload, 0)

        await recognizer.finishShutdown()
        let didUnload = await unload.value
        XCTAssertTrue(didUnload)
        await prewarm.value
        let finalPrepareCount = await recognizer.prepareCount
        XCTAssertEqual(finalPrepareCount, 1)
    }

    func testRecognizerReplacementUsesPreparedCandidate() async throws {
        let original = TestSpeechRecognizer(text: "original")
        let candidate = TestSpeechRecognizer(text: "candidate")
        let session = makeSession(recognizer: original)

        try await session.replaceRecognizer(with: candidate, name: "Test MLX")
        await session.prewarm()

        let candidatePreparations = await candidate.prepareCount
        let originalPreparations = await original.prepareCount
        let originalShutdowns = await original.shutdownCount
        XCTAssertEqual(candidatePreparations, 2)
        XCTAssertEqual(originalPreparations, 0)
        XCTAssertEqual(originalShutdowns, 1)
    }

    func testFailedRecognizerReplacementKeepsPreviousBackend() async {
        let original = TestSpeechRecognizer(text: "original")
        let candidate = TestSpeechRecognizer(text: "candidate", failPreparation: true)
        let session = makeSession(recognizer: original)

        do {
            try await session.replaceRecognizer(with: candidate, name: "Broken MLX")
            XCTFail("Expected replacement preparation to fail")
        } catch {
            // Expected.
        }
        await session.prewarm()

        let originalPreparations = await original.prepareCount
        let candidateShutdowns = await candidate.shutdownCount
        XCTAssertEqual(originalPreparations, 1)
        XCTAssertEqual(candidateShutdowns, 1)
    }

    func testCancelDuringRecognizerPreparationPreservesPreviousBackend() async {
        let original = TestSpeechRecognizer(text: "original")
        let candidate = BlockingPreparationRecognizer()
        let session = makeSession(recognizer: original)

        let replacement = Task {
            try await session.replaceRecognizer(with: candidate, name: "Test MLX")
        }
        await candidate.waitUntilPreparationStarts()
        await session.cancel()
        await candidate.finishPreparation()

        do {
            try await replacement.value
            XCTFail("Expected the cancelled replacement to stop")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected replacement error: \(error)")
        }

        await session.prewarm()
        let originalPreparations = await original.prepareCount
        let candidateShutdowns = await candidate.shutdownCount
        XCTAssertEqual(originalPreparations, 1)
        XCTAssertEqual(candidateShutdowns, 1)
    }

    func testHeldHotkeyBlocksRecognizerReplacementBeforeTurnWorkStarts() async {
        let candidate = TestSpeechRecognizer(text: "candidate")
        let session = makeSession()

        await session.handleHotkeyPress(
            eventID: 1,
            mode: .conservative,
            planning: true
        )
        do {
            try await session.replaceRecognizer(with: candidate, name: "Test MLX")
            XCTFail("Expected a held hotkey to reserve the current recognizer")
        } catch VoiceSessionRecognizerError.busy {
            // Expected.
        } catch {
            XCTFail("Unexpected replacement error: \(error)")
        }
        await session.handleHotkeyRelease(eventID: 2)
    }

    func testExternalCaptureReservationBlocksSessionWorkUntilReleased() async throws {
        let candidate = TestSpeechRecognizer(text: "candidate")
        let session = makeSession()
        let reservationID = try await session.reserveExternalCapture()

        do {
            try await session.replaceRecognizer(with: candidate, name: "Test MLX")
            XCTFail("Expected the external capture to reserve the current recognizer")
        } catch VoiceSessionRecognizerError.busy {
            // Expected.
        } catch {
            XCTFail("Unexpected replacement error: \(error)")
        }

        await session.releaseExternalCapture(reservationID: reservationID)
        try await session.replaceRecognizer(with: candidate, name: "Test MLX")
    }

    func testExternalCaptureReservationRejectsQueuedHotkeyRelease() async {
        let session = makeSession()
        await session.handleHotkeyPress(
            eventID: 1,
            mode: .conservative,
            planning: true
        )
        await session.handleHotkeyRelease(eventID: 2)

        do {
            _ = try await session.reserveExternalCapture()
            XCTFail("Expected queued hotkey work to block an external capture")
        } catch {
            // Expected.
        }
    }

    func testCancelStopsTextThatIsStillBeingTyped() async throws {
        let injector = TypingTargetInjector()
        let session = makeSession(
            recognizer: TestSpeechRecognizer(text: "type this"), injector: injector)
        await session.beginDictation(mode: .conservative)
        let turn = Task { await session.endCapture() }
        await injector.typingStarted.wait()

        await session.cancel()

        let stopped = await injector.stopped
        XCTAssertTrue(stopped, "typing must have ended by the time cancel returns")
        await turn.value
    }

    func testOtherSpeechIsHeldForExactlyTheRecording() async throws {
        let log = Mutex<[String]>([])
        let session = makeSession(
            recognizer: LoggingRecognizer { entry in log.withLock { $0.append(entry) } },
            injector: TypingTargetInjector(duration: .zero),
            onMicrophoneChange: { isOpen in
                log.withLock { $0.append(isOpen ? "hold speech" : "allow speech") }
            })
        await session.beginDictation(mode: .conservative)
        XCTAssertEqual(log.withLock { $0 }, ["hold speech", "record"])
        await session.endCapture()
        XCTAssertEqual(
            log.withLock { $0 }, ["hold speech", "record", "stop recording", "allow speech"])

        await session.beginDictation(mode: .conservative)
        await session.cancel()
        XCTAssertEqual(log.withLock { $0 }.last, "allow speech")
    }

    func testReleasingTheHotkeyWhileAnAnswerIsStoppingDoesNotStartRecording() async throws {
        let recordings = Mutex(0)
        let speechOutput = BlockingSpeechOutput(isSlowToStop: true)
        let session = makeSession(
            speechOutput: speechOutput,
            onMicrophoneChange: { isOpen in if isOpen { recordings.withLock { $0 += 1 } } })
        let turn = try await speakAnswer(on: session, through: speechOutput)

        await session.handleHotkeyPress(eventID: 1, mode: .conservative, planning: true)
        await speechOutput.stopping.wait()
        await session.handleHotkeyRelease(eventID: 2)
        await speechOutput.stopRelease.open()
        await turn.value
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(recordings.withLock { $0 }, 1, "only the first turn may record")
        // The hotkey was the planning one, so the listener has moved on from
        // the answer.
        let speeches = await speechOutput.speeches
        XCTAssertEqual(speeches, 1)
    }

    func testAnAnswerInterruptedByADictationIsSpokenAgain() async throws {
        let speechOutput = BlockingSpeechOutput()
        let injector = TypingTargetInjector(duration: .zero)
        let phases = AsyncStream<VoiceSessionPhase>.makeStream()
        let session = makeSession(
            injector: injector, speechOutput: speechOutput,
            onPresentation: { phases.continuation.yield($0.phase) })
        let turn = try await speakAnswer(on: session, through: speechOutput)

        await session.handleHotkeyPress(eventID: 1, mode: .conservative, planning: false)
        await turn.value
        // The recording before the answer was the question.
        _ = await phases.stream.drop { $0 != .speaking }.first { $0 == .listening }
        await session.handleHotkeyRelease(eventID: 2)
        await speechOutput.waitUntilSpeaking()
        let inserted = await injector.inserted
        XCTAssertEqual(inserted, "Unused.", "the dictation must finish first")

        // Stopping it is final.
        let stopped = await session.stopSpeaking()
        XCTAssertTrue(stopped)
        try await Task.sleep(for: .milliseconds(200))
        let speeches = await speechOutput.speeches
        XCTAssertEqual(speeches, 2)
    }

    func testADictationWaitsForAStoppedAnswerAndDoesNotReviveIt() async throws {
        for presses in [1, 2] {
            let speechOutput = BlockingSpeechOutput(isSlowToStop: true)
            let injector = TypingTargetInjector(duration: .zero)
            let phases = AsyncStream<VoiceSessionPhase>.makeStream()
            let recordings = Mutex(0)
            let scheduler = SpeechScheduler(limit: 4)
            let session = makeSession(
                injector: injector,
                speechOutput: ScheduledSpeechOutput(engine: speechOutput, scheduler: scheduler),
                onMicrophoneChange: { isOpen in
                    if isOpen { recordings.withLock { $0 += 1 } }
                    scheduler.setMicrophoneOpen(isOpen)
                },
                onPresentation: { phases.continuation.yield($0.phase) })
            let turn = try await speakAnswer(on: session, through: speechOutput)

            scheduler.stopSpeaking()
            await speechOutput.stopping.wait()
            for press in 1...presses {
                if press > 1 { await session.handleHotkeyRelease(eventID: 2) }
                await session.handleHotkeyPress(
                    eventID: UInt64(press * 2 - 1), mode: .conservative, planning: false)
                // Time for the press to reach the answer, which is still stopping.
                try await Task.sleep(for: .milliseconds(50))
            }
            // The first recording was the question.
            XCTAssertEqual(recordings.withLock { $0 }, 1, "\(presses): the answer was still heard")

            await speechOutput.stopRelease.open()
            await turn.value
            _ = await phases.stream.drop { $0 != .speaking }.first { $0 == .listening }
            await session.handleHotkeyRelease(eventID: 4)
            try await Task.sleep(for: .milliseconds(200))
            let inserted = await injector.inserted
            XCTAssertEqual(inserted, "Unused.", "\(presses) presses")
            let speeches = await speechOutput.speeches
            XCTAssertEqual(speeches, 1, "\(presses) presses")
        }
    }

    func testATapOfTheHotkeyAsAStoppedAnswerEndsDoesNotReviveIt() async throws {
        // Without protection this fails in about one round of seven.
        for round in 0..<100 {
            let speechOutput = BlockingSpeechOutput(isSlowToStop: true)
            let scheduler = SpeechScheduler(limit: 4)
            let session = makeSession(
                injector: TypingTargetInjector(duration: .zero),
                speechOutput: ScheduledSpeechOutput(engine: speechOutput, scheduler: scheduler),
                onMicrophoneChange: { scheduler.setMicrophoneOpen($0) })
            let turn = try await speakAnswer(on: session, through: speechOutput)
            scheduler.stopSpeaking()
            await speechOutput.stopping.wait()
            let priority: TaskPriority = [.high, .medium, .low, .background][round % 4]
            await Task(priority: priority) {
                await session.handleHotkeyPress(eventID: 1, mode: .conservative, planning: false)
                try? await Task.sleep(for: .milliseconds(1))
                await session.handleHotkeyRelease(eventID: 2)
            }.value
            await speechOutput.stopRelease.open()
            await turn.value
            try await Task.sleep(for: .milliseconds(5))
            let speeches = await speechOutput.speeches
            guard speeches == 1 else {
                await session.cancel()
                return XCTFail("the answer came back in round \(round)")
            }
        }
    }

    func testAnOldTeardownDoesNotLetSpeechIntoANewerRecording() async throws {
        let recognizer = BlockingFirstCancelRecognizer(text: "a new dictation")
        let transport = TestAgentTransport(response: "Unused")
        let changes = Mutex<[Bool]>([])
        let session = makeSession(
            recognizer: recognizer, injector: TypingTargetInjector(duration: .zero),
            onMicrophoneChange: { isOpen in changes.withLock { $0.append(isOpen) } })
        try await session.connectPlanning(transport: transport, configuration: configuration)
        await session.beginPlanningTurn()
        await transport.simulateUnexpectedDisconnect(reason: "agent exited")
        await recognizer.waitUntilFirstCancellationStarts()
        await session.disconnectPlanning()
        await session.beginDictation(mode: .conservative)

        await recognizer.finishFirstCancellation()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes.withLock { $0.last }, true, "speech must stay held")
        await session.endCapture()
        XCTAssertEqual(changes.withLock { $0.last }, false)
    }

    func testAFailureFromACancelledDictationLeavesTheNextOneAlone() async throws {
        let recognizer = StallingRecognizer()
        let changes = Mutex<[Bool]>([])
        let session = makeSession(
            recognizer: recognizer, injector: TypingTargetInjector(duration: .zero),
            onMicrophoneChange: { isOpen in changes.withLock { $0.append(isOpen) } })
        let cancelled = Task { await session.beginDictation(mode: .conservative) }
        await recognizer.stalled.wait()
        await session.cancel()
        await session.beginDictation(mode: .conservative)
        await recognizer.failure.open()
        await cancelled.value

        XCTAssertEqual(changes.withLock { $0 }, [true, false, true])
        await session.endCapture()
    }

    private func speakAnswer(
        on session: VoiceSession, through speechOutput: BlockingSpeechOutput
    ) async throws -> Task<Void, Never> {
        try await session.connectPlanning(
            transport: TestAgentTransport(response: "A long answer."),
            configuration: configuration)
        await session.beginPlanningTurn()
        let turn = Task { await session.endCapture() }
        await speechOutput.waitUntilSpeaking()
        return turn
    }

    func testAFailedStartLetsOtherSpeechContinue() async throws {
        let changes = Mutex<[Bool]>([])
        let session = makeSession(onMicrophoneChange: { isOpen in
            changes.withLock { $0.append(isOpen) }
        })
        await session.beginDictation(mode: .conservative)
        XCTAssertEqual(changes.withLock { $0 }, [true, false])
    }

    func testWordsHeardBeforeTheMicrophoneIsLostAreInsertedOnRelease() async throws {
        let toldToRelease = expectation(description: "overlay stops saying Listening")
        let injector = TypingTargetInjector(duration: .zero)
        let session = makeSession(
            recognizer: InterruptedRecognizer(text: "keep these words"), injector: injector,
            onPresentation: { presentation in
                guard presentation.message.contains("Release the hotkey") else { return }
                XCTAssertEqual(presentation.phase, .finalizing)
                toldToRelease.fulfill()
            })
        await session.beginDictation(mode: .conservative)
        await fulfillment(of: [toldToRelease], timeout: 3)
        let early = await injector.inserted
        XCTAssertNil(early, "nothing may be typed while the hotkey is held")

        await session.endCapture()

        let inserted = await injector.inserted
        XCTAssertEqual(inserted, "Keep these words.")
    }

    func testAPromptCutOffByALostMicrophoneIsNotSent() async throws {
        let transport = TestAgentTransport(response: "Unused")
        let presentations = AsyncStream<VoicePresentation>.makeStream()
        let session = makeSession(
            recognizer: InterruptedRecognizer(text: "delete the branch, but only if"),
            onPresentation: { presentations.continuation.yield($0) })
        try await session.connectPlanning(transport: transport, configuration: configuration)
        await session.beginPlanningTurn()
        _ = await presentations.stream.first { $0.message.contains("say it again") }

        await session.endCapture()

        let failure = await presentations.stream.first { $0.phase == .failed }
        XCTAssertEqual(failure?.message.contains("nothing was sent"), true)
        let prompts = await transport.prompts
        XCTAssertEqual(prompts, [])
    }

    func testLosingTheMicrophoneBeforeAnyWordsReportsWhy() async throws {
        let presentations = AsyncStream<VoicePresentation>.makeStream()
        let session = makeSession(
            recognizer: InterruptedRecognizer(text: ""),
            injector: TypingTargetInjector(duration: .zero),
            onPresentation: { presentations.continuation.yield($0) })
        await session.beginDictation(mode: .conservative)
        await session.endCapture()
        presentations.continuation.finish()

        let failure = await presentations.stream.first { $0.phase == .failed }
        XCTAssertEqual(failure?.message, "The test microphone was unplugged.")
    }

    func testAnAppVoiceMayNotControlIsNamedAndOffersSettings() async throws {
        let failure = try await failedPresentation(for: .applicationNotAllowed(name: "ChatGPT"))

        XCTAssertTrue(failure.message.contains("ChatGPT"), failure.message)
        XCTAssertTrue(failure.needsAccessibilitySettings)
    }

    func testAFailureSettingsCannotFixOffersNoSettings() async throws {
        let failure = try await failedPresentation(for: .focusedElementUnavailable)

        XCTAssertFalse(failure.needsAccessibilitySettings)
    }

    private func failedPresentation(
        for error: TargetInjectionError
    ) async throws -> VoicePresentation {
        let presentations = AsyncStream<VoicePresentation>.makeStream()
        let session = makeSession(
            injector: FailingTargetInjector(error: error),
            onPresentation: { presentations.continuation.yield($0) }
        )
        await session.beginDictation(mode: .conservative)
        presentations.continuation.finish()
        let failure = await presentations.stream.first { $0.phase == .failed }
        return try XCTUnwrap(failure)
    }

    private var configuration: AgentConfiguration {
        AgentConfiguration(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            projectURL: FileManager.default.temporaryDirectory
        )
    }

    private func makeSession(
        recognizer: any SpeechRecognizing = TestSpeechRecognizer(text: "unused"),
        injector: any TargetInjecting = FailingTargetInjector(),
        speechOutput: any SpeechOutputting = TestSpeechOutput(),
        historyStore: EncryptedHistoryStore? = nil,
        onMicrophoneChange: @escaping @Sendable (Bool) -> Void = { _ in },
        onPresentation: @escaping VoiceSession.PresentationHandler = { _ in }
    ) -> VoiceSession {
        VoiceSession(
            recognizer: recognizer,
            cleaner: TestPromptCleaner(),
            injector: injector,
            speechOutput: speechOutput,
            historyStore: historyStore,
            onMicrophoneChange: onMicrophoneChange,
            onPresentation: onPresentation
        )
    }
}

private struct TestPromptCleaner: PromptCleaning {
    func clean(
        _ transcript: VoiceCore.Transcript,
        mode _: CleanupMode,
        protectedSpans _: [ProtectedSpan]
    ) async -> CleanedPrompt {
        let source = transcript.text
        let cleaned = source.prefix(1).uppercased() + source.dropFirst()
        return CleanedPrompt(text: cleaned + ".", source: .deterministic)
    }
}

private struct FailingTargetInjector: TargetInjecting {
    var error: any Error = VoiceCoreError.unavailable("The test does not use a focused target.")

    @MainActor
    func captureTarget() throws -> InputTarget { throw error }

    @MainActor
    func insert(_: String, into _: InputTarget) async throws { throw error }
}

@MainActor
private final class TypingTargetInjector: TargetInjecting {
    nonisolated let typingStarted = AsyncGate()
    private let duration: Duration
    private(set) var inserted: String?
    private(set) var stopped = false

    nonisolated init(duration: Duration = .seconds(10)) {
        self.duration = duration
    }

    func captureTarget() throws -> InputTarget {
        InputTarget(
            pid: 1, element: AXUIElementCreateApplication(1), bundleIdentifier: nil, window: nil,
            fingerprint: TargetFingerprint(role: nil, subrole: nil, frame: nil))
    }

    func insert(_ text: String, into _: InputTarget) async throws {
        await typingStarted.open()
        defer { stopped = true }
        try await Task.sleep(for: duration)
        inserted = text
    }
}

/// The first preparation waits, then fails; later ones succeed.
private actor StallingRecognizer: SpeechRecognizing {
    nonisolated let stalled = AsyncGate()
    nonisolated let failure = AsyncGate()
    private var hasStalled = false

    func prepare(contextualStrings _: [String]) async throws {
        guard !hasStalled else { return }
        hasStalled = true
        await stalled.open()
        await failure.wait()
        throw VoiceCoreError.unavailable("The first model failed to load.")
    }

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func stop() {}
    func cancel() {}
}

private struct LoggingRecognizer: SpeechRecognizing {
    let log: @Sendable (String) -> Void

    func prepare(contextualStrings _: [String]) async throws {}

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        log("record")
        return AsyncThrowingStream { continuation in
            continuation.yield(
                TranscriptEvent(text: "hello", startTime: 0, duration: 1, isFinal: true))
            continuation.finish()
        }
    }

    func stop() async throws { log("stop recording") }
    func cancel() async {}
}

private struct InterruptedRecognizer: SpeechRecognizing {
    let text: String

    func prepare(contextualStrings _: [String]) async throws {}

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(
                TranscriptEvent(text: text, startTime: 0, duration: 1, isFinal: true))
            continuation.finish(
                throwing: VoiceCoreError.unavailable("The test microphone was unplugged."))
        }
    }

    func stop() async throws {}
    func cancel() async {}
}

private actor TestSpeechRecognizer: SpeechRecognizing {
    private let text: String
    private let failPreparation: Bool
    private(set) var cancelCount = 0
    private(set) var prepareCount = 0
    private(set) var shutdownCount = 0

    init(text: String, failPreparation: Bool = false) {
        self.text = text
        self.failPreparation = failPreparation
    }

    func prepare(contextualStrings _: [String]) async throws {
        prepareCount += 1
        if failPreparation {
            throw VoiceCoreError.unavailable("Test recognizer preparation failed.")
        }
    }

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        let pair = AsyncThrowingStream<TranscriptEvent, Error>.makeStream()
        pair.continuation.yield(
            TranscriptEvent(
                text: text,
                startTime: 0,
                duration: 1,
                isFinal: true,
                confidence: 1
            )
        )
        pair.continuation.finish()
        return pair.stream
    }

    func stop() async throws {}

    func cancel() {
        cancelCount += 1
    }

    func shutdown() {
        shutdownCount += 1
    }
}

private actor BlockingPreparationRecognizer: SpeechRecognizing {
    private let preparationStarted = AsyncGate()
    private let preparationRelease = AsyncGate()
    private(set) var shutdownCount = 0

    func waitUntilPreparationStarts() async {
        await preparationStarted.wait()
    }

    func finishPreparation() async {
        await preparationRelease.open()
    }

    func prepare(contextualStrings _: [String]) async throws {
        await preparationStarted.open()
        await preparationRelease.wait()
    }

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func stop() async throws {}

    func cancel() {}

    func shutdown() {
        shutdownCount += 1
    }
}

/// A recognizer that reports cancellation while the session still owns the capture.
private actor CancellingStartRecognizer: SpeechRecognizing {
    private(set) var prepareCount = 0

    func prepare(contextualStrings _: [String]) {
        prepareCount += 1
    }

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        throw CancellationError()
    }

    func stop() {}

    func cancel() {}

    func shutdown() {}
}

/// Its microphone opens only when told to, or not at all once cancelled.
private actor OpeningRecognizer: SpeechRecognizing {
    nonisolated let opening = AsyncGate()
    nonisolated let cancelled = AsyncGate()
    nonisolated let deliverAudio = AsyncGate()
    private let honorsCancellation: Bool
    private var isCancelled = false
    private(set) var startCount = 0

    init(honorsCancellation: Bool) { self.honorsCancellation = honorsCancellation }

    func prepare(contextualStrings _: [String]) {}

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        startCount += 1
        isCancelled = false
        await opening.open()
        await deliverAudio.wait()
        if isCancelled, honorsCancellation { throw CancellationError() }
        return AsyncThrowingStream { continuation in
            continuation.yield(
                TranscriptEvent(
                    text: "said after the release", startTime: 0, duration: 1, isFinal: true))
            continuation.finish()
        }
    }

    func stop() {}

    func cancel() async {
        isCancelled = true
        await cancelled.open()
    }

    func shutdown() {}
}

private actor BlockingShutdownRecognizer: SpeechRecognizing {
    private let shutdownStarted = AsyncGate()
    private let shutdownRelease = AsyncGate()
    private(set) var prepareCount = 0

    func waitUntilShutdownStarts() async {
        await shutdownStarted.wait()
    }

    func finishShutdown() async {
        await shutdownRelease.open()
    }

    func prepare(contextualStrings _: [String]) {
        prepareCount += 1
    }

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func stop() {}

    func cancel() {}

    func shutdown() async {
        await shutdownStarted.open()
        await shutdownRelease.wait()
    }
}

private actor BlockingFirstCancelRecognizer: SpeechRecognizing {
    private let text: String
    private let firstCancellationStarted = AsyncGate()
    private let firstCancellationRelease = AsyncGate()
    private var shouldBlockCancellation = true

    init(text: String) {
        self.text = text
    }

    func waitUntilFirstCancellationStarts() async {
        await firstCancellationStarted.wait()
    }

    func finishFirstCancellation() async {
        await firstCancellationRelease.open()
    }

    func prepare(contextualStrings _: [String]) {}

    func start() async throws -> AsyncThrowingStream<TranscriptEvent, Error> {
        let pair = AsyncThrowingStream<TranscriptEvent, Error>.makeStream()
        pair.continuation.yield(
            TranscriptEvent(
                text: text,
                startTime: 0,
                duration: 1,
                isFinal: true,
                confidence: 1
            )
        )
        pair.continuation.finish()
        return pair.stream
    }

    func stop() {}

    func cancel() async {
        guard shouldBlockCancellation else { return }
        shouldBlockCancellation = false
        await firstCancellationStarted.open()
        await firstCancellationRelease.wait()
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let currentWaiters = waiters
        waiters.removeAll()
        for waiter in currentWaiters {
            waiter.resume()
        }
    }
}

private actor TestSpeechOutput: SpeechOutputting {
    private(set) var spoken: [String] = []
    private(set) var stopCount = 0

    func speak(_ text: String, voiceIdentifier _: String?) {
        spoken.append(text)
    }

    func stopImmediately() {
        stopCount += 1
    }
}

private actor BlockingSpeechOutput: SpeechOutputting {
    nonisolated let stopping = AsyncGate()
    nonisolated let stopRelease = AsyncGate()
    private let isSlowToStop: Bool
    private let starts: AsyncStream<Void>
    private let startContinuation: AsyncStream<Void>.Continuation
    private var playbackContinuation: CheckedContinuation<Void, any Error>?
    private(set) var interruptionCount = 0
    private(set) var speeches = 0

    init(isSlowToStop: Bool = false) {
        self.isSlowToStop = isSlowToStop
        let pair = AsyncStream<Void>.makeStream()
        starts = pair.stream
        startContinuation = pair.continuation
    }

    func speak(_: String, voiceIdentifier _: String?) async throws {
        speeches += 1
        startContinuation.yield(())
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                playbackContinuation = continuation
            }
        } onCancel: {
            Task { await stopImmediately() }
        }
    }

    func stopImmediately() async {
        guard let playbackContinuation else { return }
        self.playbackContinuation = nil
        interruptionCount += 1
        if isSlowToStop {
            await stopping.open()
            await stopRelease.wait()
        }
        playbackContinuation.resume(throwing: CancellationError())
    }

    func waitUntilSpeaking() async {
        for await _ in starts.prefix(1) {}
    }
}

private enum TestAgentError: LocalizedError, Sendable {
    case failedSessionStart

    var errorDescription: String? {
        "The test agent refused to start a session."
    }
}

private actor TestAgentTransport: AgentTransport {
    private let failSessionStart: Bool
    private let response: String
    private(set) var configurationOptions: [AgentSessionConfigurationOption]
    private(set) var interruptionCount = 0
    private(set) var disconnectCount = 0
    private(set) var prompts: [String] = []
    private var disconnectHandler: (@Sendable (String) -> Void)?

    init(
        response: String = "Test response",
        failSessionStart: Bool = false,
        configurationOptions: [AgentSessionConfigurationOption] = []
    ) {
        self.response = response
        self.failSessionStart = failSessionStart
        self.configurationOptions = configurationOptions
    }

    func connect(_: AgentConfiguration) async throws {}

    func startOrResume(sessionID _: String?) async throws -> AgentSession {
        if failSessionStart {
            throw TestAgentError.failedSessionStart
        }
        return AgentSession(
            id: "test-session",
            configurationOptions: configurationOptions
        )
    }

    func send(_ prompt: String) async throws -> AsyncThrowingStream<AgentEvent, Error> {
        prompts.append(prompt)
        let pair = AsyncThrowingStream<AgentEvent, Error>.makeStream()
        pair.continuation.yield(.connected)
        pair.continuation.yield(.messageDelta(response))
        pair.continuation.yield(.messageCompleted(response))
        pair.continuation.yield(.turnCompleted)
        pair.continuation.finish()
        return pair.stream
    }

    func interrupt() {
        interruptionCount += 1
    }

    func setDisconnectHandler(_ handler: (@Sendable (String) -> Void)?) {
        disconnectHandler = handler
    }

    func simulateUnexpectedDisconnect(reason: String) {
        disconnectHandler?(reason)
    }

    func setSessionConfiguration(
        id: String,
        value: AgentSessionConfigurationValue
    ) async throws -> [AgentSessionConfigurationOption] {
        guard let index = configurationOptions.firstIndex(where: { $0.id == id }),
            configurationOptions[index].accepts(value)
        else {
            throw VoiceCoreError.unavailable("Test configuration is unavailable.")
        }
        configurationOptions[index] = configurationOptions[index]
            .replacingCurrentValue(value)
        return configurationOptions
    }

    func disconnect() {
        disconnectCount += 1
    }
}

private struct FailingHistoryKeyProvider: HistoryKeyProviding {
    func loadOrCreateKey() throws -> SymmetricKey {
        throw HistoryKeyProviderError.keychain(errSecInteractionNotAllowed)
    }
}
