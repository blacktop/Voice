import Foundation
import Synchronization

/// Where to begin when narration starts over after a dictation: at the top,
/// or in a long document at the paragraph that was being read. Also keeps a
/// paused narration from being resumed while the microphone is open.
final class NarrationProgress: Sendable {
    /// Hearing this much again is worse than losing the thread.
    static let longestRepeat: Duration = .seconds(120)

    struct Start: Equatable {
        let block: Int
        let isRepeat: Bool
    }

    private struct State {
        var hasBegun = false
        /// The paragraphs where this attempt began and where it is now.
        var first = 0
        var current = 0
        /// How much of this attempt was heard before `hearingSince`.
        var heard = Duration.zero
        var hearingSince: ContinuousClock.Instant?
        var isPaused = false
        var isMicrophoneOpen = false
        var announcement: Task<Void, Never>?

        mutating func stopHearing(at now: ContinuousClock.Instant) {
            if let hearingSince { heard += hearingSince.duration(to: now) }
            hearingSince = nil
        }
    }

    private let state = Mutex(State())

    var isPaused: Bool { state.withLock { $0.isPaused } }

    func begin() -> Start {
        state.withLock { state in
            let first = state.heard > Self.longestRepeat ? state.current : state.first
            let start = Start(block: first, isRepeat: state.hasBegun)
            state = State(
                hasBegun: true, first: first, current: first,
                isMicrophoneOpen: state.isMicrophoneOpen)
            return start
        }
    }

    /// Records that `block` has started to be heard.
    func reached(_ block: Int, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            state.current = block
            state.hearingSince = state.hearingSince ?? now
        }
    }

    /// Records that this attempt can no longer be heard.
    func end(at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.stopHearing(at: now) }
    }

    func pause(at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            state.stopHearing(at: now)
            state.isPaused = true
        }
    }

    /// Returns false, leaving the narration paused, while the microphone is open.
    func resume(at now: ContinuousClock.Instant = .now) -> Bool {
        state.withLock { state in
            guard !state.isMicrophoneOpen else { return false }
            state.isPaused = false
            state.hearingSince = now
            return true
        }
    }

    /// What is said about a pause must not reach the microphone either.
    func announcePause(_ announcement: Task<Void, Never>) {
        let isTooLate = state.withLock { state in
            state.announcement = announcement
            return state.isMicrophoneOpen
        }
        if isTooLate { announcement.cancel() }
    }

    /// Returns whether the narration is paused, and so has nothing to stop.
    func microphoneOpened() -> Bool {
        let (isPaused, announcement) = state.withLock { state in
            state.isMicrophoneOpen = true
            return (state.isPaused, state.announcement)
        }
        announcement?.cancel()
        return isPaused
    }

    func microphoneClosed() { state.withLock { $0.isMicrophoneOpen = false } }
}
