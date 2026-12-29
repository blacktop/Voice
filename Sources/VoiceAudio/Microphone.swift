import AVFAudio
import Foundation
import os

public enum MicrophoneError: LocalizedError, Sendable {
    /// macOS does not let Voice record.
    case notAllowed
    /// It could not be opened, or it opened and delivered nothing.
    case unavailable
    /// It stopped during a capture and did not come back.
    case lost

    public var errorDescription: String? {
        let advice =
            " Check or reconnect the input device in System Settings, then try again."
        return switch self {
        case .notAllowed:
            "Voice may not use the microphone. Allow it in System Settings under Privacy & "
                + "Security, Microphone."
        case .unavailable: "Voice could not start the selected microphone." + advice
        case .lost: "The microphone stopped and did not come back." + advice
        }
    }
}

/// The microphone, for one capture at a time.
///
/// Core Audio stops an audio engine when its hardware changes format, and Bluetooth
/// headsets do that routinely: opening the microphone of a pair of AirPods switches them
/// to a headset mode that runs at 24 kHz on one day and 48 kHz on another. So a change
/// does not end a capture. The microphone is opened again in the format it has by then,
/// and the capture goes on after a gap. The same happens when it goes silent.
///
/// Every capture gets a new engine. Building one makes AirPods switch before the engine
/// starts. One kept from an earlier capture starts first, and the switch then stops it: 17
/// of the starts logged on 2026-12-29, and none with a new engine.
///
/// Every engine call runs on `queue`, away from the thread that reports a change, where
/// taking an engine down can deadlock.
public actor Microphone {
    public typealias BufferHandler = @Sendable (AVAudioPCMBuffer) -> Void
    public typealias FailureHandler = @Sendable (any Error) -> Void

    private final class Capture {
        let onBuffer: BufferHandler
        let onFailure: FailureHandler
        let ready: AsyncThrowingStream<Void, any Error>.Continuation
        let start = SuspendingClock.now
        var isReady = false
        var source: (any MicrophoneSource)?
        /// When the capture fails unless audio arrives; nil once the microphone is heard.
        var deadline: SuspendingClock.Instant?
        /// When audio was last heard before the wait for it began.
        var lastHeard = SuspendingClock.now

        init(
            onBuffer: @escaping BufferHandler,
            onFailure: @escaping FailureHandler,
            ready: AsyncThrowingStream<Void, any Error>.Continuation
        ) {
            self.onBuffer = onBuffer
            self.onFailure = onFailure
            self.ready = ready
        }
    }

    private static let logger = Logger(subsystem: "io.blacktop.Voice", category: "microphone")

    private let queue = DispatchSerialQueue(
        label: "io.blacktop.Voice.microphone", qos: .userInteractive)
    private let gate = MicrophoneGate()
    private let makeSource: @Sendable () -> any MicrophoneSource
    private let audioTimeout: Duration
    private let retryInterval: Duration
    private var capture: Capture?
    /// Identifies the latest attempt to open a source, so that reports about an earlier
    /// one are ignored.
    private var attempt = 0

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    /// - Parameter prefersBuiltIn: whether to record with the Mac's own microphone when the
    ///   default input is a Bluetooth one. Asked each time the microphone is opened.
    public init(prefersBuiltIn: @escaping @Sendable () -> Bool) {
        self.init(makeSource: {
            if prefersBuiltIn(), let device = BuiltInMicrophone.standIn() {
                return AudioDeviceSource(device: device)
            }
            return AudioEngineSource()
        })
    }

    /// - Parameters:
    ///   - audioTimeout: how long the microphone may be silent before it is opened again,
    ///     and how long after that before the capture fails. Time spent inside Core Audio
    ///     does not count: it blocks for about 2.5 s while AirPods finish a switch.
    ///   - retryInterval: the pause before another attempt when a source fails to open.
    init(
        makeSource: @escaping @Sendable () -> any MicrophoneSource,
        audioTimeout: Duration = .seconds(2),
        retryInterval: Duration = .milliseconds(100)
    ) {
        self.makeSource = makeSource
        self.audioTimeout = audioTimeout
        self.retryInterval = retryInterval
    }

    /// Opens the microphone and returns once it hears something. An engine that started
    /// proves little: a Bluetooth input can deliver nothing, or something else until its
    /// link is up. One that is silent for `audioTimeout` is muted, and also counts.
    ///
    /// - Parameters:
    ///   - onBuffer: receives the audio in mono, one buffer at a time. The sample rate can
    ///     differ from one buffer to the next.
    ///   - onFailure: called at most once, after the last buffer, when a capture that had
    ///     started ends by itself.
    ///
    /// Neither handler may call `stop()` before it returns.
    public func start(
        onBuffer: @escaping BufferHandler,
        onFailure: @escaping FailureHandler
    ) async throws {
        try Task.checkCancellation()
        end()
        let ready = AsyncThrowingStream<Void, any Error>.makeStream()
        let capture = Capture(
            onBuffer: onBuffer, onFailure: onFailure, ready: ready.continuation)
        self.capture = capture
        open()
        for try await _ in ready.stream { return }
        // The stream ends without a value or an error only when this task is cancelled.
        if self.capture === capture { end() }
        throw CancellationError()
    }

    /// Ends the capture. No handler runs after this returns. A microphone that is still
    /// opening records nothing said after the call. One that is open hands over its last
    /// buffer, which can reach past the call by the time it takes to close: at most 20 ms
    /// in 48 closes logged on 2026-12-29. A `start` that still waits for audio throws
    /// `CancellationError`.
    public nonisolated func stop() {
        gate.beginStopping()
        queue.sync {
            assumeIsolated { $0.end() }
            gate.finishStopping()
        }
    }

    /// Opens a source for the capture, in place of the one it has.
    private func open() {
        guard let capture else { return }
        let start = SuspendingClock.now
        closeSource()
        // Set once until audio arrives, so repeated changes cannot extend it.
        if capture.deadline == nil {
            capture.lastHeard = gate.lastBuffer
            capture.deadline = start + audioTimeout
        }
        attempt += 1
        let attempt = attempt
        guard
            gate.open(
                attempt: attempt, onBuffer: capture.onBuffer,
                onAudio: report { $0.heardAudio(attempt: attempt) })
        else { return }
        let source = makeSource()
        let needsLink = source.needsLink
        do {
            try source.open(
                onBuffer: { [gate] in
                    gate.deliver($0, from: attempt, needsLink: needsLink)
                },
                onChange: report { $0.sourceChanged(attempt: attempt) })
            capture.source = source
            gate.hasOpened()
        } catch let error as MicrophoneError {
            return fail(error)
        } catch {
            gate.close()
            Self.logger.error("opening failed: \(error.localizedDescription, privacy: .public)")
            run(after: retryInterval) { if $0.attempt == attempt { $0.open() } }
        }
        // Time spent inside Core Audio does not count.
        capture.deadline? += start.duration(to: .now)
        checkAudio(attempt: attempt)
    }

    /// A change can also leave the source running. `checkAudio` notices if it is silent.
    private func sourceChanged(attempt: Int) {
        guard attempt == self.attempt, capture?.source?.isRunning == false else { return }
        Self.logger.notice("the audio hardware changed; opening the microphone again")
        open()
    }

    private func heardAudio(attempt: Int) {
        guard attempt == self.attempt, let capture, capture.source != nil,
            capture.deadline != nil
        else { return }
        capture.deadline = nil
        guard !capture.isReady else {
            let gap = capture.lastHeard.duration(to: gate.lastBuffer)
            Self.logger.notice("audio is back after \(gap, privacy: .public)")
            return
        }
        let wait = capture.start.duration(to: .now)
        Self.logger.notice("the microphone was ready after \(wait, privacy: .public)")
        capture.isReady = true
        capture.ready.yield()
        capture.ready.finish()
    }

    /// Runs again whenever audio could have been missing for too long, until the next attempt.
    private func checkAudio(attempt: Int) {
        guard attempt == self.attempt, let capture else { return }
        let left = SuspendingClock.now.duration(
            to: capture.deadline ?? gate.lastBuffer + audioTimeout)
        if left > .zero {
            run(after: left) { $0.checkAudio(attempt: attempt) }
        } else if capture.deadline == nil {
            Self.logger.notice("the microphone went silent; opening it again")
            open()
        } else if capture.source != nil, gate.lastBuffer > capture.lastHeard {
            Self.logger.notice("the microphone delivers only silence")
            heardAudio(attempt: attempt)
            checkAudio(attempt: attempt)
        } else {
            fail(capture.isReady ? .lost : .unavailable)
        }
    }

    private func fail(_ error: MicrophoneError) {
        guard let capture else { return }
        Self.logger.error("capture failed: \(error.localizedDescription, privacy: .public)")
        end(throwing: error)
        if capture.isReady { capture.onFailure(error) }
    }

    private func end(throwing error: any Error = CancellationError()) {
        guard let capture else { return }
        closeSource()
        self.capture = nil
        capture.ready.finish(throwing: error)
    }

    private func closeSource() {
        // The source first: closing the gate before it would drop the last buffer.
        capture?.source?.close()
        capture?.source = nil
        gate.close()
    }

    /// A closure that runs `body` here when it is called, on any thread.
    private func report(
        _ body: @escaping @Sendable (isolated Microphone) -> Void
    ) -> @Sendable () -> Void {
        { [weak self, queue] in
            queue.async { [weak self] in self?.assumeIsolated(body) }
        }
    }

    private func run(
        after delay: Duration, _ body: @escaping @Sendable (isolated Microphone) -> Void
    ) {
        queue.asyncAfter(deadline: .now() + delay / .seconds(1)) { [weak self] in
            self?.assumeIsolated(body)
        }
    }
}
