import Foundation

/// Speaks through a `SpeechScheduler`. Stopping ends only the speech asked for
/// here, never another caller's message.
public actor ScheduledSpeechOutput: SpeechOutputting {
    private let engine: any SpeechOutputting
    private let scheduler: SpeechScheduler
    private var current: (id: UUID, task: Task<Void, any Error>)?

    public init(engine: any SpeechOutputting, scheduler: SpeechScheduler) {
        self.engine = engine
        self.scheduler = scheduler
    }

    public func speak(_ text: String, voiceIdentifier: String?) async throws {
        try await speak(text, voiceIdentifier: voiceIdentifier, onPlaybackStarted: {})
    }

    public func speak(
        _ text: String, voiceIdentifier: String?,
        onPlaybackStarted: @escaping @Sendable () -> Void
    ) async throws {
        await stopImmediately()
        let id = UUID()
        let task = Task { [engine, scheduler] in
            try await scheduler.speak {
                try await engine.speak(
                    text, voiceIdentifier: voiceIdentifier, onPlaybackStarted: onPlaybackStarted)
            }
        }
        current = (id, task)
        defer { if current?.id == id { current = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Every caller waits until the speech has ended, even if another one has
    /// already stopped it.
    public func stopImmediately() async {
        let task = current?.task
        task?.cancel()
        _ = await task?.result
    }
}
