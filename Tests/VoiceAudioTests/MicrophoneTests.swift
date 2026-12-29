import AVFAudio
import Foundation
import Synchronization
import XCTest

@testable import VoiceAudio

final class MicrophoneTests: XCTestCase {
    func testStartWaitsForAudio() async throws {
        let hardware = FakeHardware()
        let heard = Heard()
        let microphone = hardware.microphone()
        let start = Task { try await heard.start(microphone) }

        try await hardware.waitForSources(1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(heard.hasStarted)

        hardware.latest.deliver(rate: 48_000)
        try await start.value
        XCTAssertEqual(heard.rates, [48_000])
        microphone.stop()
    }

    /// Peak levels in dB of every 10 ms from AirPods, logged on 2026-12-29. What is said
    /// before their link is up is lost.
    func testAirPodsAreReadyOnceTheirLinkIsUp() async throws {
        let silence = [Double](repeating: -.infinity, count: 40)
        let live = [-127, -72, -61, -46, -46, -47, -45, -48, -48, -47.0]
        let leftover = [
            -8, -10, -11, -15, -22, -44, -49, -67, -79, -88, -105, -111, -128, -135, -152, -159,
            -175, -184, -199, -210, -223, -236, -248, -262, -272, -288, -297, -314, -322, -341.0,
        ]
        for (name, before) in [("first", silence), ("again", leftover), ("in use", [])] {
            for windows in [1, 2, 10] {
                let hardware = FakeHardware()
                hardware.needsLink = true
                let heard = Heard()
                let microphone = hardware.microphone()
                let start = Task { try await heard.start(microphone) }
                try await hardware.waitForSources(1)

                hardware.latest.deliver(levels: before, windowsPerBuffer: windows)
                await microphone.settle()
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertFalse(heard.hasStarted, "\(name), \(windows)")

                hardware.latest.deliver(levels: live + live, windowsPerBuffer: windows)
                try await start.value
                XCTAssertEqual(heard.frames, (before.count + 20 - 15) * 480, "\(name), \(windows)")
                microphone.stop()
            }
        }
    }

    func testBluetoothDropsOnlyTheOldFramesWhenOneBufferSpansTheCutoff() async throws {
        let hardware = FakeHardware()
        hardware.needsLink = true
        let microphone = hardware.microphone()
        defer { microphone.stop() }
        let samples = Mutex<[Float]>([])
        let start = Task {
            try await microphone.start(
                onBuffer: { buffer in
                    let data = UnsafeBufferPointer(
                        start: buffer.floatChannelData?.pointee, count: Int(buffer.frameLength))
                    samples.withLock { $0.append(contentsOf: data) }
                },
                onFailure: { XCTFail("Unexpected failure: \($0)") })
        }
        try await hardware.waitForSources(1)
        let old = [Double](repeating: -8, count: 15)
        let live = [Double](repeating: -40, count: 5)
        hardware.latest.deliver(levels: old + live, windowsPerBuffer: 20)
        try await start.value

        let recorded = samples.withLock { $0 }
        XCTAssertEqual(recorded.count, 2_400)
        XCTAssertTrue(recorded.allSatisfy { abs($0 - 0.01) < 0.000_001 })
    }

    func testBluetoothReplacementNeedsItsOwnBuffersToCountAsMuted() async throws {
        let leftover = [-8.0, -10, -11]
        let silence = [Double](repeating: -.infinity, count: 20)
        for (name, first, replacement) in [
            ("no buffers", leftover, []), ("only discarded audio", silence, leftover),
        ] {
            let hardware = FakeHardware()
            hardware.needsLink = true
            let microphone = hardware.microphone(audioTimeout: .milliseconds(200))
            defer { microphone.stop() }
            let heard = Heard()
            let start = Task { try await heard.start(microphone) }
            try await hardware.waitForSources(1)
            hardware.latest.deliver(levels: first, windowsPerBuffer: 10)
            hardware.latest.change()
            try await hardware.waitForSources(2)
            hardware.latest.deliver(levels: replacement, windowsPerBuffer: 3)

            await assertThrows(.unavailable) { try await start.value }
            XCTAssertFalse(heard.hasStarted, name)
            XCTAssertEqual(hardware.sources.count, 2, name)
        }
    }

    func testOpeningKeepsSamplesInOrderWhenBluetoothReusesItsBuffer() async throws {
        let hardware = FakeHardware { source in
            let rate = source.hardwareRate
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let count = AVAudioFrameCount(rate / 10)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
            buffer.frameLength = count
            let samples = buffer.floatChannelData!.pointee
            for level: Float in [1, 0.5, 0.25] {
                samples.update(repeating: level, count: Int(count))
                source.deliver(buffer)
            }
            samples.update(repeating: 0, count: Int(count))
        }
        hardware.needsLink = true
        let microphone = hardware.microphone()
        defer { microphone.stop() }
        let recorded = Mutex<[Float]>([])
        try await microphone.start(
            onBuffer: { buffer in
                let samples = UnsafeBufferPointer(
                    start: buffer.floatChannelData?.pointee, count: Int(buffer.frameLength))
                recorded.withLock { $0.append(contentsOf: samples) }
            },
            onFailure: { XCTFail("Unexpected failure: \($0)") })

        hardware.rate = 24_000
        hardware.latest.change()
        try await hardware.waitForSources(2)
        await microphone.settle()

        var expected: [Float] = []
        for rate in [48_000, 24_000] {
            expected.append(contentsOf: repeatElement(0.5, count: rate / 20))
            expected.append(contentsOf: repeatElement(0.25, count: rate / 10))
        }
        XCTAssertTrue(recorded.withLock { $0 == expected })
    }

    func testAMutedMicrophoneStartsAndSurvivesAHardwareChange() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        hardware.needsLink = true
        let heard = Heard()
        let microphone = hardware.microphone(audioTimeout: .milliseconds(200))
        let start = Task { try await heard.start(microphone) }

        for sources in 1...2 {
            try await hardware.waitForSources(sources)
            for _ in 0..<40 {
                // Faster than real time, so that the discarded 150 ms are over well before
                // the timeout, even on a busy Mac.
                hardware.latest.deliver(
                    levels: [-.infinity, -.infinity, -.infinity], windowsPerBuffer: 3)
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(heard.hasStarted)
            XCTAssertEqual(heard.failures, [])
            XCTAssertEqual(hardware.sources.count, sources)
            if sources == 1 { hardware.latest.change() }
        }
        try await start.value
        // It is still opened again when it stops without notice.
        try await hardware.waitForSources(3)
        microphone.stop()
    }

    /// The AirPods case: the engine stops because they changed to another rate.
    func testACaptureGoesOnWhenTheHardwareChangesFormat() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone()
        try await heard.start(microphone)

        for (sources, rate) in [(2, 24_000.0), (3, 48_000)] {
            hardware.rate = rate
            hardware.latest.change()
            try await hardware.waitForSources(sources)
            try await heard.waitForBuffers(sources)
        }

        XCTAssertEqual(heard.rates, [48_000, 24_000, 48_000])
        XCTAssertEqual(heard.failures, [])
        XCTAssertEqual(hardware.openSources, 1)
        microphone.stop()
        XCTAssertEqual(hardware.openSources, 0)
    }

    func testAChangeThatLeavesTheEngineRunningDoesNotReopenIt() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone()
        try await heard.start(microphone)

        hardware.latest.change(stops: false)
        hardware.latest.deliver(rate: 48_000)
        await microphone.settle()

        XCTAssertEqual(hardware.sources.count, 1)
        XCTAssertEqual(heard.rates.count, 2)
        microphone.stop()
    }

    func testAMicrophoneThatGoesSilentWithoutNoticeIsOpenedAgain() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone(audioTimeout: .milliseconds(100))
        try await heard.start(microphone)

        try await hardware.waitForSources(2)
        try await heard.waitForBuffers(2)
        XCTAssertEqual(hardware.openSources, 1)
        XCTAssertEqual(heard.failures, [])

        hardware.speaksOnOpen = false
        try await heard.waitForFailure()
        XCTAssertEqual(heard.failures, [.lost])
    }

    func testAMicrophoneThatKeepsSpeakingIsLeftAlone() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let microphone = hardware.microphone(audioTimeout: .milliseconds(200))
        try await Heard().start(microphone)
        for _ in 0..<60 {
            hardware.latest.deliver(rate: 48_000)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(hardware.sources.count, 1)
        microphone.stop()
    }

    func testAudioFromASourceThatFailedToOpenIsIgnored() async throws {
        let hardware = FakeHardware(failingOpens: 1)
        let heard = Heard()
        let microphone = hardware.microphone(retryInterval: .milliseconds(200))
        let start = Task { try await heard.start(microphone) }
        try await hardware.waitForSources(1)
        await microphone.settle()

        // Before and after the next source opens.
        for sources in 1...2 {
            try await hardware.waitForSources(sources)
            hardware.sources[0].deliver(rate: 8_000)
            await microphone.settle()
            XCTAssertFalse(heard.hasStarted)
            XCTAssertEqual(heard.rates, [])
        }

        hardware.latest.deliver(rate: 48_000)
        try await start.value
        hardware.sources[0].deliver(rate: 8_000)
        microphone.stop()
        hardware.sources[0].deliver(rate: 8_000)
        XCTAssertEqual(heard.rates, [48_000])
    }

    func testWhatIsSaidAfterStopIsNotHeardWhileTheMicrophoneReopens() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone()
        try await heard.start(microphone)

        // The next source speaks at the end of an opening that outlasts the call below.
        hardware.openingTakes = 0.3
        hardware.rate = 24_000
        hardware.latest.change()
        try await hardware.waitForSources(2)
        microphone.stop()

        XCTAssertEqual(heard.rates, [48_000])
        XCTAssertEqual(hardware.openSources, 0)
        // The next capture hears again.
        hardware.openingTakes = 0
        let next = Heard()
        try await next.start(microphone)
        XCTAssertEqual(next.rates, [24_000])
        microphone.stop()
    }

    func testStoppingWhileTheOldEngineClosesOpensNoOther() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone()
        try await heard.start(microphone)

        hardware.closingTakes = 0.3
        hardware.latest.change()
        try await waitUntil("the engine to close") { hardware.latest.isClosing }
        microphone.stop()

        XCTAssertEqual(hardware.sources.count, 1)
        XCTAssertEqual(heard.rates, [48_000])
    }

    func testTheLastAudioOfAnOpenMicrophoneIsKept() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone()
        try await heard.start(microphone)
        hardware.latest.speakOnClose(rate: 44_100)

        microphone.stop()
        XCTAssertEqual(heard.rates, [48_000, 44_100])
    }

    /// A microphone can be on any input of an audio interface.
    func testEveryChannelIsHeard() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let microphone = hardware.microphone()
        let heard = Mutex<(channels: AVAudioChannelCount, peak: Float)>((0, 0))
        try await microphone.start(
            onBuffer: { buffer in
                let samples = UnsafeBufferPointer(
                    start: buffer.floatChannelData?.pointee, count: Int(buffer.frameLength))
                heard.withLock { $0 = (buffer.format.channelCount, samples.max() ?? 0) }
            },
            onFailure: { XCTFail("Unexpected failure: \($0)") })

        for channels in [1, 2, 4, 8] {
            for active in 0..<channels {
                hardware.latest.deliver(try buffer(channels: channels, active: active))
                let heard = heard.withLock { $0 }
                XCTAssertEqual(heard.channels, 1)
                XCTAssertEqual(
                    heard.peak, 1 / Float(channels), accuracy: 0.01,
                    "input \(active + 1) of \(channels)")
            }
        }
        microphone.stop()
    }

    func testADeniedMicrophoneIsReportedAtOnce() async throws {
        let hardware = FakeHardware(failingOpens: .max, failure: MicrophoneError.notAllowed)
        let microphone = hardware.microphone()
        await assertThrows(.notAllowed) { try await Heard().start(microphone) }
        XCTAssertEqual(hardware.sources.count, 1)
    }

    func testLateReportsAboutAnEarlierSourceAreIgnored() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone()
        try await heard.start(microphone)
        let first = hardware.latest
        first.change()
        first.change()
        try await hardware.waitForSources(2)
        try await heard.waitForBuffers(2)

        first.change()
        first.deliver(rate: 48_000)
        await microphone.settle()

        XCTAssertEqual(hardware.sources.count, 2)
        XCTAssertEqual(heard.rates.count, 2)
        microphone.stop()
    }

    func testAudioFromAReplacedSourceDoesNotMakeASilentOneReady() async {
        // The report about the change is on its way before the one about the audio.
        let isFirst = Atomic(true)
        let hardware = FakeHardware(duringOpen: { source in
            guard isFirst.exchange(false, ordering: .relaxed) else { return }
            source.change()
            source.deliver(rate: 48_000)
        })
        await assertThrows(.unavailable) {
            try await Heard().start(hardware.microphone(audioTimeout: .milliseconds(100)))
        }
        XCTAssertEqual(hardware.sources.count, 2)
    }

    func testACaptureFailsOnceWhenAudioDoesNotComeBack() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone(audioTimeout: .milliseconds(100))
        try await heard.start(microphone)

        hardware.speaksOnOpen = false
        hardware.latest.change()
        try await heard.waitForFailure()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(heard.failures, [.lost])
        XCTAssertEqual(hardware.openSources, 0)
        // The next capture needs no restart of the app.
        hardware.speaksOnOpen = true
        let next = Heard()
        try await next.start(microphone)
        XCTAssertEqual(next.rates, [48_000])
        microphone.stop()
    }

    func testEndlessChangesDoNotKeepASilentCaptureAlive() async throws {
        let hardware = FakeHardware(changesOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone(audioTimeout: .milliseconds(100))

        await assertThrows(.unavailable) { try await heard.start(microphone) }
        XCTAssertGreaterThan(hardware.sources.count, 1)
        XCTAssertEqual(hardware.openSources, 0)
        XCTAssertEqual(heard.failures, [], "start already reported it")
    }

    func testOpeningIsTriedAgainWhileTheHardwareSettles() async throws {
        let hardware = FakeHardware(speaksOnOpen: true, failingOpens: 3)
        let heard = Heard()
        let microphone = hardware.microphone()

        try await heard.start(microphone)
        XCTAssertEqual(hardware.sources.count, 4)
        XCTAssertEqual(heard.rates, [48_000], "Only the successful open may contribute audio")
        microphone.stop()
    }

    func testStartFailsWhenTheMicrophoneCannotBeOpened() async throws {
        let hardware = FakeHardware(failingOpens: .max)
        let microphone = hardware.microphone(audioTimeout: .milliseconds(100))
        await assertThrows(.unavailable) { try await Heard().start(microphone) }
    }

    /// Closing and opening block for about 2.5 s together while AirPods finish a switch.
    func testTimeSpentInCoreAudioBeforeTheFirstAudioIsNotSilence() async throws {
        for delay in [\FakeHardware.closingTakes, \.openingTakes] {
            let hardware = FakeHardware()
            hardware[keyPath: delay] = 0.3
            let heard = Heard()
            let microphone = hardware.microphone(audioTimeout: .milliseconds(200))
            let start = Task { try await heard.start(microphone) }
            try await hardware.waitForSources(1)
            hardware.latest.change()
            try await hardware.waitForSources(2)
            await microphone.settle()

            hardware.latest.deliver(rate: 24_000)
            try await start.value
            XCTAssertEqual(heard.rates, [24_000])
            hardware[keyPath: delay] = 0
            microphone.stop()
        }
    }

    /// An engine from before stops when AirPods switch, which they do as it starts.
    func testEveryCaptureGetsANewEngine() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let microphone = hardware.microphone()
        for _ in 0..<2 {
            try await Heard().start(microphone)
            microphone.stop()
        }
        XCTAssertEqual(hardware.sources.map(\.wasOpened), [true, true])
    }

    func testStopEndsAStartThatWaitsForAudio() async throws {
        let hardware = FakeHardware()
        let microphone = hardware.microphone()
        let start = Task { try await Heard().start(microphone) }
        try await hardware.waitForSources(1)

        microphone.stop()
        XCTAssertEqual(hardware.openSources, 0)
        await assertCancelled(start)
    }

    func testCancellingAStartClosesTheMicrophone() async throws {
        let hardware = FakeHardware()
        let microphone = hardware.microphone()
        let start = Task { try await Heard().start(microphone) }
        try await hardware.waitForSources(1)

        start.cancel()
        await assertCancelled(start)
        XCTAssertEqual(hardware.openSources, 0)
    }

    func testStopDuringARecoveryEndsIt() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let heard = Heard()
        let microphone = hardware.microphone(
            audioTimeout: .milliseconds(100), retryInterval: .milliseconds(10))
        try await heard.start(microphone)
        hardware.failingOpens = .max
        hardware.latest.change()
        try await hardware.waitForSources(2)

        microphone.stop()
        let sources = hardware.sources.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(hardware.sources.count, sources)
        XCTAssertEqual(heard.failures, [])
    }

    func testANewCaptureReplacesTheOneBefore() async throws {
        let hardware = FakeHardware(speaksOnOpen: true)
        let microphone = hardware.microphone()
        let first = Heard()
        let second = Heard()
        try await first.start(microphone)
        try await second.start(microphone)
        hardware.latest.deliver(rate: 48_000)

        XCTAssertEqual(first.rates.count, 1)
        XCTAssertEqual(second.rates.count, 2)
        XCTAssertEqual(hardware.openSources, 1)
        microphone.stop()
    }

    /// Audio arrives on a thread of its own while the hardware changes and the capture
    /// stops. The handlers' owners rely on both promises checked here and take no lock.
    func testHandlersNeverOverlapAndNeverRunAfterStop() async throws {
        for _ in 0..<20 {
            let hardware = FakeHardware(speaksOnOpen: true)
            let microphone = hardware.microphone()
            let handler = ExclusiveHandler()
            try await microphone.start(
                onBuffer: { _ in handler.run() }, onFailure: { _ in handler.run() })
            let talking = Atomic(true)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        while talking.load(ordering: .relaxed) {
                            for source in hardware.sources { source.deliver(rate: 48_000) }
                            await Task.yield()
                        }
                    }
                }
                for _ in 0..<3 {
                    hardware.latest.change()
                    try? await Task.sleep(for: .milliseconds(1))
                }
                microphone.stop()
                handler.hasStopped.store(true, ordering: .sequentiallyConsistent)
                try? await Task.sleep(for: .milliseconds(2))
                talking.store(false, ordering: .relaxed)
            }
            XCTAssertEqual(handler.overlaps.load(ordering: .relaxed), 0)
            XCTAssertEqual(handler.lateCalls.load(ordering: .relaxed), 0)
        }
    }

    private func buffer(channels: Int, active: Int) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(
            AVAudioChannelLayout(
                layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false,
            channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16))
        buffer.frameLength = 16
        let data = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<channels {
            data[channel].update(repeating: channel == active ? 1 : 0, count: 16)
        }
        return buffer
    }

    private func assertThrows(
        _ expected: MicrophoneError, _ body: () async throws -> Void, line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? MicrophoneError, expected, line: line)
        }
    }

    private func assertCancelled(_ task: Task<Void, any Error>, line: UInt = #line) async {
        do {
            try await task.value
            XCTFail("Expected a cancellation", line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", line: line)
        }
    }
}

extension Microphone {
    /// Returns once everything reported so far has been handled.
    fileprivate func settle() {}
}

private final class ExclusiveHandler: Sendable {
    let overlaps = Atomic(0)
    let lateCalls = Atomic(0)
    let hasStopped = Atomic(false)
    private let running = Atomic(0)

    func run() {
        if running.add(1, ordering: .sequentiallyConsistent).newValue > 1 {
            overlaps.add(1, ordering: .relaxed)
        }
        if hasStopped.load(ordering: .sequentiallyConsistent) {
            lateCalls.add(1, ordering: .relaxed)
        }
        usleep(20)
        running.subtract(1, ordering: .sequentiallyConsistent)
    }
}

/// What one capture's handlers received.
private final class Heard: Sendable {
    private struct State {
        var rates: [Double] = []
        var frames = 0
        var failures: [MicrophoneError] = []
        var hasStarted = false
    }

    private let state = Mutex(State())

    var rates: [Double] { state.withLock { $0.rates } }
    var frames: Int { state.withLock { $0.frames } }
    var failures: [MicrophoneError] { state.withLock { $0.failures } }
    var hasStarted: Bool { state.withLock { $0.hasStarted } }

    func start(_ microphone: Microphone) async throws {
        try await microphone.start(
            onBuffer: { buffer in
                self.state.withLock {
                    $0.rates.append(buffer.format.sampleRate)
                    $0.frames += Int(buffer.frameLength)
                }
            },
            onFailure: { error in
                guard let error = error as? MicrophoneError else {
                    return XCTFail("Unexpected error: \(error)")
                }
                self.state.withLock { $0.failures.append(error) }
            })
        state.withLock { $0.hasStarted = true }
    }

    func waitForBuffers(_ count: Int) async throws {
        try await waitUntil("\(count) buffers") { self.rates.count >= count }
    }

    func waitForFailure() async throws {
        try await waitUntil("a failure") { !self.failures.isEmpty }
    }
}

private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw XCTestError(.timeoutWhileWaiting, userInfo: [NSLocalizedDescriptionKey: what])
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Stands in for Core Audio. Each source it makes behaves as the hardware is set to at
/// the moment the source opens.
private final class FakeHardware: Sendable {
    private struct State {
        var sources: [FakeSource] = []
        var rate = 48_000.0
        var speaksOnOpen: Bool
        var needsLink = false
        var changesOnOpen: Bool
        var failingOpens: Int
        var openingTakes: TimeInterval = 0
        var closingTakes: TimeInterval = 0
    }

    private let state: Mutex<State>
    let failure: any Error
    let duringOpen: @Sendable (FakeSource) -> Void

    init(
        speaksOnOpen: Bool = false, changesOnOpen: Bool = false, failingOpens: Int = 0,
        failure: any Error = FakeSource.OpenError(),
        duringOpen: @escaping @Sendable (FakeSource) -> Void = { _ in }
    ) {
        self.failure = failure
        self.duringOpen = duringOpen
        state = Mutex(
            State(
                speaksOnOpen: speaksOnOpen, changesOnOpen: changesOnOpen,
                failingOpens: failingOpens))
    }

    var sources: [FakeSource] { state.withLock { $0.sources } }
    var latest: FakeSource { state.withLock { $0.sources[$0.sources.count - 1] } }
    var openSources: Int { sources.count(where: \.isRunning) }
    var changesOnOpen: Bool { state.withLock { $0.changesOnOpen } }
    var rate: Double {
        get { state.withLock { $0.rate } }
        set { state.withLock { $0.rate = newValue } }
    }
    var speaksOnOpen: Bool {
        get { state.withLock { $0.speaksOnOpen } }
        set { state.withLock { $0.speaksOnOpen = newValue } }
    }
    var needsLink: Bool {
        get { state.withLock { $0.needsLink } }
        set { state.withLock { $0.needsLink = newValue } }
    }
    var openingTakes: TimeInterval {
        get { state.withLock { $0.openingTakes } }
        set { state.withLock { $0.openingTakes = newValue } }
    }
    var closingTakes: TimeInterval {
        get { state.withLock { $0.closingTakes } }
        set { state.withLock { $0.closingTakes = newValue } }
    }
    var failingOpens: Int {
        get { state.withLock { $0.failingOpens } }
        set { state.withLock { $0.failingOpens = newValue } }
    }

    func microphone(
        audioTimeout: Duration = .seconds(10), retryInterval: Duration = .milliseconds(1)
    ) -> Microphone {
        Microphone(
            makeSource: {
                let source = FakeSource(hardware: self)
                self.state.withLock { $0.sources.append(source) }
                return source
            }, audioTimeout: audioTimeout, retryInterval: retryInterval)
    }

    func failsNextOpen() -> Bool {
        state.withLock { state in
            guard state.failingOpens > 0 else { return false }
            state.failingOpens -= 1
            return true
        }
    }

    func waitForSources(_ count: Int) async throws {
        try await waitUntil("\(count) sources") {
            sources.count >= count && latest.wasOpened
        }
    }
}

private final class FakeSource: MicrophoneSource, Sendable {
    private struct State {
        var hasEngine = false
        var isRunning = false
        var wasOpened = false
        var isClosing = false
        var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
        var onChange: (@Sendable () -> Void)?
        var rateOnClose: Double?
    }

    struct OpenError: Error {}

    private let hardware: FakeHardware
    private let state = Mutex(State())

    init(hardware: FakeHardware) { self.hardware = hardware }

    var hasEngine: Bool { state.withLock { $0.hasEngine } }
    var isRunning: Bool { state.withLock { $0.isRunning } }
    var needsLink: Bool { hardware.needsLink }
    var hardwareRate: Double { hardware.rate }
    var wasOpened: Bool { state.withLock { $0.wasOpened } }
    var isClosing: Bool { state.withLock { $0.isClosing } }

    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onChange: @escaping @Sendable () -> Void
    ) throws {
        // Destroying the old one later would take AirPods out of headset mode.
        XCTAssertNotEqual(hardware.sources.dropLast().last?.hasEngine, true, "Two engines at once")
        let fails = hardware.failsNextOpen()
        state.withLock { state in
            state.hasEngine = !fails
            state.wasOpened = true
            state.isRunning = !fails
            state.onBuffer = onBuffer
            state.onChange = onChange
        }
        if hardware.openingTakes > 0 { Thread.sleep(forTimeInterval: hardware.openingTakes) }
        hardware.duringOpen(self)
        if hardware.speaksOnOpen { deliver(rate: hardware.rate) }
        if fails { throw hardware.failure }
        if hardware.changesOnOpen { change() }
    }

    func close() {
        state.withLock { $0.isClosing = true }
        if hardware.closingTakes > 0 { Thread.sleep(forTimeInterval: hardware.closingTakes) }
        if let rate = state.withLock({ $0.rateOnClose }) { deliver(rate: rate) }
        state.withLock { state in
            state.isRunning = false
            state.hasEngine = false
        }
    }

    /// Hands over one more buffer while it closes, as an engine can.
    func speakOnClose(rate: Double) { state.withLock { $0.rateOnClose = rate } }

    /// Delivers audio with the given peak level in dB in every 10 ms.
    func deliver(levels: [Double], windowsPerBuffer: Int) {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        for start in stride(from: 0, to: levels.count, by: windowsPerBuffer) {
            let levels = levels[start..<min(start + windowsPerBuffer, levels.count)]
            let count = AVAudioFrameCount(levels.count * 480)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
            buffer.frameLength = count
            for (window, level) in levels.enumerated() {
                (buffer.floatChannelData![0] + window * 480)
                    .update(repeating: Float(pow(10, level / 20)), count: 480)
            }
            deliver(buffer)
        }
    }

    /// Delivers silence.
    func deliver(rate: Double) {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16)!
        buffer.frameLength = 16
        deliver(buffer)
    }

    /// Keeps its handlers after `close()`, like a buffer or report already on its way.
    func deliver(_ buffer: AVAudioPCMBuffer) { state.withLock { $0.onBuffer }?(buffer) }

    func change(stops: Bool = true) {
        let onChange = state.withLock { state in
            if stops { state.isRunning = false }
            return state.onChange
        }
        onChange?()
    }
}
