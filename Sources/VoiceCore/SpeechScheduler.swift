import Foundation
import Synchronization

public enum SpeechSchedulerError: LocalizedError, Equatable {
    case busy
    case full(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .busy:
            "Voice is already speaking."
        case .full(let limit):
            "Voice already has \(limit) messages waiting to be spoken. Try again later."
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
    }

    private struct Speaker: Sendable {
        let id: UUID
        var attempt: Task<Void, any Error>?
        var isInterrupted = false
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

    private let limit: Int
    private let state = Mutex(State())

    /// `limit` bounds the messages waiting behind the current one.
    public init(limit: Int) {
        self.limit = limit
    }

    /// Waits for this message's turn, then runs `body` until its speech ends.
    /// `body` is cancelled when the microphone opens and runs again afterwards.
    /// Cancelling the calling task gives up the turn for good.
    ///
    /// `skipIfBusy` refuses instead of queueing behind another message, but
    /// still waits for the microphone. `onWait` runs with the scheduler locked.
    public func speak(
        skipIfBusy: Bool = false, onWait: @Sendable () -> Void = {},
        body: @escaping @Sendable () async throws -> Void
    ) async throws {
        let id = UUID()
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
                guard !Task.isCancelled, state.speaking?.isInterrupted == false else {
                    return nil
                }
                let attempt = Task { try await body() }
                state.speaking?.attempt = attempt
                return attempt
            }
            if let attempt {
                let result = await withTaskCancellationHandler {
                    await attempt.result
                } onCancel: {
                    attempt.cancel()
                }
                let isInterrupted = state.withLock { $0.speaking?.isInterrupted == true }
                guard case .failure = result, isInterrupted, !Task.isCancelled else {
                    finish()
                    return try result.get()
                }
            }
            try await waitForTurn(id) { state in
                state.speaking = nil
                return 0
            }
        }
    }

    public func setMicrophoneOpen(_ isOpen: Bool) {
        let (interrupted, next) = state.withLock { state in
            state.isMicrophoneOpen = isOpen
            if isOpen { state.speaking?.isInterrupted = true }
            return (isOpen ? state.speaking?.attempt : nil, state.startNext())
        }
        interrupted?.cancel()
        next?.resume()
    }

    var waitingCount: Int { state.withLock { $0.waiting.count } }

    /// `position` returns the place in the queue, or throws to refuse.
    private func waitForTurn(
        _ id: UUID, at position: (inout State) throws -> Int
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { turn in
                let (refusal, next) = state.withLock {
                    state -> ((any Error)?, CheckedContinuation<Void, any Error>?) in
                    do {
                        let index = try position(&state)
                        guard !Task.isCancelled else { throw CancellationError() }
                        state.waiting.insert(Waiter(id: id, turn: turn), at: index)
                        return (nil, state.startNext())
                    } catch {
                        return (error, state.startNext())
                    }
                }
                if let refusal { turn.resume(throwing: refusal) }
                next?.resume()
            }
        } onCancel: {
            let abandoned = state.withLock { state in
                state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0) }
            }
            abandoned?.turn.resume(throwing: CancellationError())
        }
    }

    private func finish() {
        let next = state.withLock { state in
            state.speaking = nil
            return state.startNext()
        }
        next?.resume()
    }
}
