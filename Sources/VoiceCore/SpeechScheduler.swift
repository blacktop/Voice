import Foundation
import Synchronization

public enum SpeechSchedulerError: LocalizedError, Equatable {
    case busy
    case full(limit: Int)
    /// The listener ended the message with `stopSpeaking`.
    case stopped

    public var errorDescription: String? {
        switch self {
        case .busy:
            "Voice is already speaking."
        case .full(let limit):
            "Voice already has \(limit) messages waiting to be spoken. Try again later."
        case .stopped:
            "Stopped from Voice's menu."
        }
    }
}

/// Decides when Voice speaks: one message at a time, in the order they were
/// asked for, and never while the microphone is open.
///
/// Opening the microphone stops the current message. It is spoken again, ahead
/// of the others, once the microphone closes, because a listener who has just
/// dictated no longer remembers how it began. This is a lock rather than an
/// actor so that opening and closing the microphone apply in order. Tasks are
/// resumed and cancelled only after unlocking: both take the task's own lock,
/// which is held while its cancellation handler waits for this one.
public final class SpeechScheduler: Sendable {
    private struct Waiter: Sendable {
        let id: UUID
        let turn: CheckedContinuation<Void, any Error>
        /// A dictation interrupted it, so it is still the current message.
        let isInterrupted: Bool
    }

    private struct Speaker: Sendable {
        let id: UUID
        var attempt: Task<Void, any Error>?
        var interruption: Interruption?
    }

    private enum Interruption: Sendable {
        /// The message is spoken again.
        case microphone
        case stopped
    }

    private struct State: Sendable {
        var waiting: [Waiter] = []
        var speaking: Speaker?
        var isMicrophoneOpen = false

        /// The message whose turn has come, for the caller to resume.
        mutating func startNext() -> CheckedContinuation<Void, any Error>? {
            guard speaking == nil, !isMicrophoneOpen, !waiting.isEmpty else { return nil }
            let next = waiting.removeFirst()
            speaking = Speaker(id: next.id)
            return next.turn
        }
    }

    /// Whether a message has its turn, for one reader.
    public let isSpeaking: AsyncStream<Bool>
    private let isSpeakingUpdates: AsyncStream<Bool>.Continuation
    private let limit: Int
    private let state = Mutex(State())

    /// `limit` bounds the messages waiting behind the current one.
    public init(limit: Int) {
        self.limit = limit
        (isSpeaking, isSpeakingUpdates) = AsyncStream.makeStream(
            bufferingPolicy: .bufferingNewest(1))
    }

    /// Waits for this message's turn, then runs `body` until its speech ends.
    /// `body` is cancelled when the microphone opens and runs again afterwards.
    /// Cancelling the calling task gives up the turn for good. `stopSpeaking`
    /// does too, and makes this throw `.stopped` however `body` ends.
    ///
    /// `skipIfBusy` refuses instead of queueing behind another message, but
    /// still waits for the microphone. `onWait` runs with the scheduler locked.
    /// `onInterrupted` runs when `body` has ended for a dictation or, given
    /// true, for good. It can keep the next message back until this one is silent.
    public func speak(
        skipIfBusy: Bool = false, onWait: @Sendable () -> Void = {},
        onInterrupted: @Sendable (_ isFinal: Bool) async -> Void = { _ in },
        body: @escaping @Sendable () async throws -> Void
    ) async throws {
        let id = UUID()
        defer { finish(id) }
        try await waitForTurn(id) { state in
            if skipIfBusy, state.speaking != nil || !state.waiting.isEmpty {
                throw SpeechSchedulerError.busy
            }
            guard state.waiting.count < limit else {
                throw SpeechSchedulerError.full(limit: limit)
            }
            if state.speaking != nil || state.isMicrophoneOpen { onWait() }
            return state.waiting.count
        }
        while true {
            // The microphone can open between the turn coming and this point, so
            // speech begins only in the same step that makes it stoppable.
            let attempt = state.withLock { state -> Task<Void, any Error>? in
                guard !Task.isCancelled, let speaker = state.speaking,
                    speaker.interruption == nil
                else { return nil }
                let attempt = Task { try await body() }
                state.speaking?.attempt = attempt
                return attempt
            }
            let result = await withTaskCancellationHandler {
                await attempt?.result
            } onCancel: {
                attempt?.cancel()
            }
            let interruption = state.withLock { $0.speaking?.interruption }
            if interruption == .stopped {
                await onInterrupted(true)
                throw SpeechSchedulerError.stopped
            }
            if case .success = result { return }
            if let result, interruption == nil || Task.isCancelled { return try result.get() }
            await onInterrupted(false)
            try await waitForTurn(id, isInterrupted: true) { state in
                // Stopped just now, so it ends above instead of waiting again.
                guard state.speaking?.interruption != .stopped else { return nil }
                state.speaking = nil
                return 0
            }
        }
    }

    public func setMicrophoneOpen(_ isOpen: Bool) {
        let (interrupted, next) = update { state in
            state.isMicrophoneOpen = isOpen
            if isOpen, state.speaking?.interruption == nil {
                state.speaking?.interruption = .microphone
            }
            return (isOpen ? state.speaking?.attempt : nil, state.startNext())
        }
        interrupted?.cancel()
        next?.resume()
    }

    /// Ends the current message for good, even if a dictation has just
    /// interrupted it. The next one starts.
    public func stopSpeaking() {
        let (attempt, interrupted) = update { state in
            var interrupted: Waiter?
            if state.speaking == nil, let first = state.waiting.first, first.isInterrupted {
                // It takes its turn back, only to end.
                interrupted = state.waiting.removeFirst()
                state.speaking = Speaker(id: first.id)
            }
            state.speaking?.interruption = .stopped
            return (state.speaking?.attempt, interrupted)
        }
        attempt?.cancel()
        interrupted?.turn.resume()
    }

    var waitingCount: Int { state.withLock { $0.waiting.count } }

    /// `position` returns the place in the queue, nil to keep the turn the
    /// message has, or throws to refuse.
    private func waitForTurn(
        _ id: UUID, isInterrupted: Bool = false, at position: (inout State) throws -> Int?
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { turn in
                let (refusal, next) = update {
                    state -> ((any Error)?, CheckedContinuation<Void, any Error>?) in
                    do {
                        guard let index = try position(&state) else { return (nil, turn) }
                        guard !Task.isCancelled else { throw CancellationError() }
                        state.waiting.insert(
                            Waiter(id: id, turn: turn, isInterrupted: isInterrupted), at: index)
                        return (nil, state.startNext())
                    } catch {
                        return (error, state.startNext())
                    }
                }
                if let refusal { turn.resume(throwing: refusal) }
                next?.resume()
            }
        } onCancel: {
            let abandoned = update { state in
                state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0) }
            }
            abandoned?.turn.resume(throwing: CancellationError())
        }
    }

    /// Gives up the turn, if this message has it.
    private func finish(_ id: UUID) {
        let next = update { state in
            if state.speaking?.id == id { state.speaking = nil }
            return state.startNext()
        }
        next?.resume()
    }

    /// Reports `isSpeaking` while locked, so the reader ends up with the latest.
    private func update<Value: Sendable>(
        _ change: (inout State) throws -> Value
    ) rethrows -> Value {
        try state.withLock { state in
            defer { isSpeakingUpdates.yield(state.speaking != nil) }
            return try change(&state)
        }
    }
}
