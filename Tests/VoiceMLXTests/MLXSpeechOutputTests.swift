import Foundation
import Synchronization
import VoiceMLXRuntime
import XCTest

@testable import VoiceMLX

final class MLXSpeechOutputTests: XCTestCase {
    func testPlaybackBufferScalesAmplitudeLinearly() throws {
        let samples: [Float] = [-1, -0.5, 0, 0.25, 1]
        let buffer = try SpeechChunkPlayer(volume: { 0.25 }).makeBuffer(
            samples: samples, sampleRate: 24_000)
        let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
        XCTAssertEqual(
            Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))),
            [-0.25, -0.125, 0, 0.0625, 0.25]
        )
    }

    func testDefaultPlaybackBufferPreservesSamplesExactly() throws {
        let samples: [Float] = [-0.9, -0.0, 0, 0.1, 0.9]
        let buffer = try SpeechChunkPlayer().makeBuffer(samples: samples, sampleRate: 24_000)
        let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
        XCTAssertEqual(
            UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)).map(\.bitPattern),
            samples.map(\.bitPattern)
        )
    }

    func testCheckpointCatalogPinsImmutableRevisions() {
        for checkpoint in MLXSpeechCheckpoint.allCases {
            XCTAssertEqual(
                checkpoint.revision.count,
                40,
                "\(checkpoint) must pin a full commit hash, not a branch name"
            )
            XCTAssertTrue(
                checkpoint.revision.allSatisfy(\.isHexDigit),
                "\(checkpoint) revision must be a commit hash"
            )
            XCTAssertTrue(checkpoint.repositoryID.contains("/"))
            XCTAssertFalse(checkpoint.displayName.isEmpty)
            XCTAssertFalse(checkpoint.approximateDownload.isEmpty)
        }

        let repositories = MLXSpeechCheckpoint.allCases.map(\.repositoryID)
        XCTAssertEqual(
            Set(repositories).count,
            repositories.count,
            "Each checkpoint must map to a distinct repository"
        )
    }

    func testVoiceModeSelectsTheMatchingCheckpointVariant() {
        let clip = URL(fileURLWithPath: "/tmp/reference.wav")

        XCTAssertEqual(
            MLXSpeechCheckpoint.checkpoint(
                tier: .small,
                configuration: .preset(.ryan, style: nil)
            ),
            .customVoiceSmall
        )
        XCTAssertEqual(
            MLXSpeechCheckpoint.checkpoint(
                tier: .large,
                configuration: .preset(.aiden, style: "calm")
            ),
            .customVoiceLarge
        )
        XCTAssertEqual(
            MLXSpeechCheckpoint.checkpoint(
                tier: .small,
                configuration: .cloned(
                    referenceAudioURL: clip,
                    transcript: "hello",
                    style: nil
                )
            ),
            .baseSmall
        )
        XCTAssertEqual(
            MLXSpeechCheckpoint.checkpoint(
                tier: .large,
                configuration: .cloned(
                    referenceAudioURL: clip,
                    transcript: "hello",
                    style: "Korean accent"
                )
            ),
            .baseLarge
        )
        // VoiceDesign ships only at 1.7B, so the tier is ignored.
        for tier in MLXSpeechModelTier.allCases {
            XCTAssertEqual(
                MLXSpeechCheckpoint.checkpoint(
                    tier: tier,
                    configuration: .designed(description: "a narrator")
                ),
                .voiceDesignLarge
            )
        }
    }

    func testCheckpointFamilies() {
        for checkpoint in MLXSpeechCheckpoint.allCases {
            switch checkpoint {
            case .breezeExperimental:
                XCTAssertEqual(checkpoint.family, .breeze)
            case .customVoiceSmall, .customVoiceLarge, .baseSmall, .baseLarge, .voiceDesignLarge:
                XCTAssertEqual(checkpoint.family, .qwen3)
            }
        }
    }

    func testBreezeRejectsPresetVoicesBeforeSynthesizing() async {
        let runtime = RecordingMLXTTSRuntime()
        let output = MLXSpeechOutput(
            runtime: runtime,
            configuration: .preset(.ryan, style: nil),
            checkpoint: .breezeExperimental
        )

        do {
            try await output.speak("hello", voiceIdentifier: nil)
            XCTFail("Expected a preset voice to be rejected on Breeze")
        } catch let error as MLXSpeechOutputError {
            XCTAssertEqual(error, .presetVoiceUnsupported(.breezeExperimental))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let requested = await runtime.requestedTexts
        XCTAssertTrue(requested.isEmpty, "Nothing should reach the runtime")
    }

    func testVoiceRequestAssembly() {
        let plain = MLXSpeechOutput.voiceRequest(for: .preset(.ryan, style: nil))
        XCTAssertEqual(plain.voiceInstruction, "Ryan")
        XCTAssertNil(plain.referenceAudioURL)
        XCTAssertEqual(plain.sampling, MLXTTSSampling(topK: 50))

        let steady = MLXTTSSampling(temperature: 0.5, topK: 50, seed: 42)
        let seeded = MLXSpeechOutput.voiceRequest(
            for: .designed(description: "a narrator"), sampling: steady)
        XCTAssertEqual(seeded.sampling, steady)
        let utterances = MLXSpeechOutput.utterances(
            for: [
                SpeechNarrationBlock(role: .heading, text: "Title"),
                SpeechNarrationBlock(role: .narrator, text: "Body."),
            ],
            voices: .cast(narrator: .preset(.ryan, style: nil)), sampling: steady,
            streaming: false
        )
        XCTAssertEqual(utterances.map(\.request.sampling), [steady, steady])

        let styled = MLXSpeechOutput.voiceRequest(
            for: .preset(.aiden, style: "  calm and slow ")
        )
        XCTAssertEqual(styled.voiceInstruction, "Aiden, calm and slow.")

        let alreadyPunctuated = MLXSpeechOutput.voiceRequest(
            for: .preset(.ryan, style: "excited.")
        )
        XCTAssertEqual(alreadyPunctuated.voiceInstruction, "Ryan, excited.")

        let blankStyle = MLXSpeechOutput.voiceRequest(
            for: .preset(.ryan, style: "   ")
        )
        XCTAssertEqual(blankStyle.voiceInstruction, "Ryan")

        let designed = MLXSpeechOutput.voiceRequest(
            for: .designed(description: " A deep South African narrator ")
        )
        XCTAssertEqual(
            designed.voiceInstruction,
            "A deep South African narrator"
        )

        let clip = URL(fileURLWithPath: "/tmp/bmo.wav")
        let cloned = MLXSpeechOutput.voiceRequest(
            for: .cloned(
                referenceAudioURL: clip,
                transcript: "Who wants to play video games?",
                style: nil
            )
        )
        XCTAssertNil(cloned.voiceInstruction)
        XCTAssertEqual(cloned.referenceAudioURL, clip)
        XCTAssertEqual(cloned.referenceTranscript, "Who wants to play video games?")

        let accentedClone = MLXSpeechOutput.voiceRequest(
            for: .cloned(
                referenceAudioURL: clip,
                transcript: "Who wants to play video games?",
                style: "with a slight Korean accent"
            )
        )
        XCTAssertEqual(
            accentedClone.voiceInstruction,
            "with a slight Korean accent"
        )
        XCTAssertEqual(accentedClone.referenceAudioURL, clip)
    }

    func testVoiceIdentifiersMatchCheckpointSpeakerNames() {
        // rawValue is sent to the model as the speaker name; the checkpoint's
        // English presets are exactly Ryan and Aiden.
        XCTAssertEqual(
            MLXSpeechVoice.allCases.map(\.rawValue).sorted(),
            ["Aiden", "Ryan"]
        )
    }

    func testStopDuringSynthesisStartupPreventsLatePlayback() async throws {
        try await checkStopDuringSynthesisStartup(narration: false)
    }

    func testStopDuringNarrationStartupPreventsLatePlayback() async throws {
        try await checkStopDuringSynthesisStartup(narration: true)
    }

    private func checkStopDuringSynthesisStartup(narration: Bool) async throws {
        let runtime = SuspendingMLXTTSRuntime()
        let output = MLXSpeechOutput(
            runtime: runtime,
            configuration: .preset(.ryan, style: nil)
        )
        let speech = Task {
            if narration {
                try await output.narrate(
                    [SpeechNarrationBlock(role: .narrator, text: "Do not play this.")])
            } else {
                try await output.speak("Do not play this.", voiceIdentifier: nil)
            }
        }
        await runtime.waitUntilSynthesisStarts()

        // Stop runs concurrently because it waits for the speech task, which is
        // parked inside the fake until it is released. Releasing only after the
        // cancellation has landed means synthesis then succeeds, so nothing but
        // `speak` itself can turn this into a `CancellationError`.
        let stopped = Task { await output.stopImmediately() }
        await runtime.waitUntilCancelled()
        await runtime.releaseSynthesis()
        await stopped.value

        do {
            try await speech.value
            XCTFail("Expected stop during startup to cancel the speech operation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLongTextIsSynthesizedOneSegmentAtATime() async throws {
        let runtime = RecordingMLXTTSRuntime()
        let output = MLXSpeechOutput(
            runtime: runtime,
            configuration: .preset(.ryan, style: nil)
        )
        let sentence = "The build finished and every check passed."
        let text = Array(repeating: sentence, count: 20).joined(separator: " ")

        do {
            try await output.speak(text, voiceIdentifier: nil)
            XCTFail("the recording runtime produces no audio")
        } catch let error as MLXSpeechOutputError {
            XCTAssertEqual(error, .noAudioProduced)
        }

        // Asserted against the text itself rather than against
        // `SpeechTextSegmenter.segments(for:)`, which is what the code under
        // test calls — comparing the two would pass however it segmented.
        let requested = await runtime.requestedTexts
        XCTAssertEqual(requested.count, 3, "expected three synthesis calls: \(requested)")
        XCTAssertEqual(
            requested.joined(separator: " "),
            text,
            "segmentation must not lose, reorder, or invent text"
        )
        for segment in requested {
            XCTAssertLessThanOrEqual(segment.count, SpeechTextSegmenter.defaultBudget, segment)
            XCTAssertTrue(segment.hasSuffix("."), "segment must end a sentence: \(segment)")
        }
    }

    func testPlaybackBufferQueueBlocksAtCapacityUntilPlaybackCompletes() async throws {
        let queue = PlaybackBufferQueue(capacity: 2)
        let first = try await queue.reserve()
        let second = try await queue.reserve()

        let thirdReservation = Task {
            try await queue.reserve()
        }
        for _ in 0..<100 where queue.waitingProducerCount == 0 {
            await Task.yield()
        }

        XCTAssertEqual(queue.pendingBufferCount, 2)
        XCTAssertEqual(queue.waitingProducerCount, 1)

        queue.complete(first)
        let third = try await thirdReservation.value
        XCTAssertEqual(queue.pendingBufferCount, 2)
        XCTAssertEqual(queue.waitingProducerCount, 0)

        queue.complete(second)
        queue.complete(third)
        try await queue.awaitDrain()
        XCTAssertEqual(queue.pendingBufferCount, 0)
    }

    func testPlaybackBufferQueueCancellationReleasesBlockedProducer() async throws {
        let queue = PlaybackBufferQueue(capacity: 1)
        _ = try await queue.reserve()
        let blockedReservation = Task {
            try await queue.reserve()
        }
        for _ in 0..<100 where queue.waitingProducerCount == 0 {
            await Task.yield()
        }

        queue.cancel()

        do {
            _ = try await blockedReservation.value
            XCTFail("Expected cancellation to release the blocked producer with an error")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(queue.pendingBufferCount, 0)
    }

    func testPlaybackBufferQueueReportsWhenLaterAudioStartsToBeHeard() async throws {
        let queue = PlaybackBufferQueue(capacity: 2)
        let heard = Mutex<[String]>([])
        func mark(_ name: String) { queue.mark { heard.withLock { $0.append(name) } } }
        mark("first")
        let first = try await queue.reserve()
        let second = try await queue.reserve()
        mark("third")
        XCTAssertEqual(heard.withLock { $0 }, ["first"])
        // The third buffer takes the place of the first, which has played.
        let third = Task { try await queue.reserve() }
        for _ in 0..<100 where queue.waitingProducerCount == 0 { await Task.yield() }
        queue.complete(first)
        _ = try await third.value
        XCTAssertEqual(heard.withLock { $0 }, ["first"])
        queue.complete(second)
        XCTAssertEqual(heard.withLock { $0 }, ["first", "third"])

        mark("never heard")
        queue.cancel()
        mark("after stopping")
        XCTAssertEqual(heard.withLock { $0 }, ["first", "third", "after stopping"])
    }

    func testACancelledProducerReportsNothingAsHeard() async throws {
        let queue = PlaybackBufferQueue(capacity: 1)
        let isHeard = Mutex(false)
        let producer = Task {
            while !Task.isCancelled { await Task.yield() }
            // Cancelling emptied the queue, so this would be reached at once.
            queue.mark { isHeard.withLock { $0 = true } }
        }
        producer.cancel()
        queue.cancel()
        await producer.value
        XCTAssertFalse(isHeard.withLock { $0 })
    }

    func testPlaybackBufferQueueIgnoresStoppedGenerationCompletions() async throws {
        let queue = PlaybackBufferQueue(capacity: 1)
        let stale = try await queue.reserve()
        queue.cancel()
        let current = try await queue.reserve()

        queue.complete(stale)

        XCTAssertEqual(queue.pendingBufferCount, 1)
        queue.complete(current)
        XCTAssertEqual(queue.pendingBufferCount, 0)
    }
}

/// Suspends inside `synthesize` until `releaseSynthesis()`, and reports when it
/// observes cancellation without acting on it.
///
/// Staying deaf to cancellation is what gives the stop test its teeth: this fake
/// only ever returns normally, so a `CancellationError` reaching the test can
/// only have come from `MLXSpeechOutput`'s own cancellation checks.
actor SuspendingMLXTTSRuntime: MLXTTSRuntimeServing {
    private let synthesisStarts: AsyncStream<Void>
    private let synthesisStartContinuation: AsyncStream<Void>.Continuation
    private let cancellations: AsyncStream<Void>
    private let cancellationContinuation: AsyncStream<Void>.Continuation
    private var synthesisRelease: CheckedContinuation<Void, Never>?

    init() {
        let starts = AsyncStream<Void>.makeStream()
        synthesisStarts = starts.stream
        synthesisStartContinuation = starts.continuation
        let cancels = AsyncStream<Void>.makeStream()
        cancellations = cancels.stream
        cancellationContinuation = cancels.continuation
    }

    func prepare() async throws {}

    func synthesize(
        text _: String,
        request _: MLXTTSVoiceRequest,
        language _: String
    ) async throws -> AsyncThrowingStream<MLXTTSAudioChunk, Error> {
        synthesisStartContinuation.yield(())
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                synthesisRelease = continuation
            }
        } onCancel: {
            cancellationContinuation.yield(())
        }
        return AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func unload() async {}

    func waitUntilSynthesisStarts() async {
        for await _ in synthesisStarts.prefix(1) {}
    }

    /// Returns once the synthesis task has been cancelled, so a test can let
    /// synthesis finish normally afterwards and still be sure the cancellation
    /// landed first.
    func waitUntilCancelled() async {
        for await _ in cancellations.prefix(1) {}
    }

    func releaseSynthesis() {
        synthesisRelease?.resume()
        synthesisRelease = nil
    }
}

/// Records the text of every synthesis and answers with one empty chunk.
/// `SpeechChunkPlayer` skips empty sample buffers, so the test never starts a
/// real audio engine.
private actor RecordingMLXTTSRuntime: MLXTTSRuntimeServing {
    private(set) var requestedTexts: [String] = []

    func prepare() async throws {}

    func synthesize(
        text: String,
        request _: MLXTTSVoiceRequest,
        language _: String
    ) async throws -> AsyncThrowingStream<MLXTTSAudioChunk, Error> {
        requestedTexts.append(text)
        return AsyncThrowingStream { continuation in
            continuation.yield(MLXTTSAudioChunk(samples: [], sampleRate: 24000))
            continuation.finish()
        }
    }

    func unload() async {}
}
