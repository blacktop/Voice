import Darwin
import Dispatch
import Foundation
import Synchronization
import VoiceCore

/// What the app tells a program that asked for its turn to speak. The program
/// makes the sound itself, so the app never receives what is said.
enum SpeechTurnEvent: Codable, Equatable, Sendable {
    case waiting
    case start
    /// Be quiet now. The microphone is open, so begin again at the next `start`,
    /// unless `isFinal`: then the listener stopped this message. Older programs
    /// and apps do not know `isFinal`.
    case stop(isFinal: Bool? = nil)
    /// Not to be spoken, because something else is speaking.
    case busy
    case refused(String)
}

enum SpeechTurnServer {
    /// Holds a turn for `peer` until it disconnects. That is how a program says
    /// it has finished, and it also happens when the program is killed.
    static func serve(_ peer: Int32, wait: Bool, scheduler: SpeechScheduler) async {
        let events = EventWriter(peer: peer)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await disconnection(of: peer) }
            group.addTask {
                do {
                    try await scheduler.speak(
                        skipIfBusy: !wait, onWait: { events.send(.waiting) },
                        onInterrupted: { isFinal in
                            events.send(.stop(isFinal: isFinal))
                            guard isFinal else { return }
                            // Ends the programs that do not know `isFinal`. A new
                            // event would make them speak on by themselves.
                            events.send(.busy)
                            // The program disconnects once it is silent, which
                            // cancels this. One that hangs must not keep the turn.
                            try? await Task.sleep(for: .seconds(10))
                        }
                    ) {
                        events.send(.start)
                        while true { try await Task.sleep(for: .seconds(3600)) }
                    }
                } catch SpeechSchedulerError.busy {
                    events.send(.busy)
                } catch SpeechSchedulerError.stopped {
                    // The program knows already.
                } catch {
                    events.send(.refused(error.localizedDescription))
                }
            }
            await group.next()
            group.cancelAll()
        }
        await events.flush()
    }

    /// Returns only once the source has let go of the descriptor, so the caller
    /// can close it.
    private static func disconnection(of peer: Int32) async {
        let source = DispatchSource.makeReadSource(
            fileDescriptor: peer, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            // A program has nothing to send after its request, so data ends
            // the turn just as a disconnection does.
            var byte: UInt8 = 0
            if Darwin.read(peer, &byte, 1) < 0, errno == EAGAIN || errno == EINTR { return }
            source.cancel()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                source.setCancelHandler { continuation.resume() }
                source.resume()
            }
        } onCancel: {
            source.cancel()
        }
    }

    /// Sends events in order without making the scheduler wait for the peer.
    private final class EventWriter: Sendable {
        private let peer: Int32
        private let queue = DispatchQueue(label: "io.blacktop.Voice.speech-turn")

        init(peer: Int32) { self.peer = peer }

        func send(_ event: SpeechTurnEvent) {
            queue.async { [peer] in
                // A peer that has gone away ends its turn by disconnecting.
                try? NotificationSocket.send(
                    event, to: peer, until: .now.advanced(by: .seconds(1)))
            }
        }

        func flush() async {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume() }
            }
        }
    }
}

/// A program's side of taking turns with everything else Voice says.
public enum SpeechTurn {
    public enum Outcome: Sendable {
        case spoke
        /// The listener stopped it.
        case stopped
        /// Something else is speaking and the caller chose not to wait.
        case busy
        /// Voice is not running, or predates turns. `body` has not run.
        case unavailable
    }

    private enum Signal: Sendable {
        case app(SpeechTurnEvent)
        case appLeft
        case finished(UUID)
    }

    /// Asks the running app for a turn and runs `body` when it comes. The app
    /// is never launched for this.
    ///
    /// `body` is cancelled when the microphone opens and runs again when it
    /// closes. If it can keep quiet by itself until `onStart`, because its
    /// listener paused it, `onStop` returns true and `body` is left alone. If
    /// the app quits, `body` carries on without it.
    public static func take(
        wait: Bool,
        onWaiting: @escaping @Sendable () -> Void,
        onStart: @escaping @Sendable () -> Void = {},
        onStop: @escaping @Sendable () -> Bool = { false },
        body: @escaping @Sendable () async throws -> Void
    ) async throws -> Outcome {
        try await take(
            at: nil, appIdentity: nil, wait: wait, onWaiting: onWaiting, onStart: onStart,
            onStop: onStop, body: body)
    }

    static func take(
        at path: String?, appIdentity: NotificationAppIdentity?, wait: Bool,
        onWaiting: @escaping @Sendable () -> Void,
        onStart: @escaping @Sendable () -> Void = {},
        onStop: @escaping @Sendable () -> Bool = { false },
        body: @escaping @Sendable () async throws -> Void
    ) async throws -> Outcome {
        guard let descriptor = await connect(path, appIdentity: appIdentity, wait: wait) else {
            return .unavailable
        }
        let (signals, signal) = AsyncStream<Signal>.makeStream()
        let connection = Connection(descriptor: descriptor)
        defer { connection.end() }
        connection.read(
            onEvent: { signal.yield(.app($0)) }, onEnd: { signal.yield(.appLeft) })

        var hasStarted = false
        var attempt: (id: UUID, task: Task<Void, any Error>)?
        func startUnlessSpeaking() {
            hasStarted = true
            onStart()
            guard attempt == nil else { return }
            let id = UUID()
            attempt = (
                id,
                Task {
                    defer { signal.yield(.finished(id)) }
                    try await body()
                }
            )
        }
        // Ends without a decision only when the calling task is cancelled.
        for await next in signals {
            switch next {
            case .app(.waiting):
                onWaiting()
            case .app(.start):
                startUnlessSpeaking()
            case .app(.stop(isFinal: true)):
                attempt?.task.cancel()
                _ = await attempt?.task.result
                return .stopped
            case .app(.stop):
                guard let current = attempt, !onStop() else { continue }
                current.task.cancel()
                // If it ended normally, `finished` says so, unless a final stop
                // came first.
                if case .failure = await current.task.result { attempt = nil }
            case .app(.busy):
                return .busy
            case .app(.refused(let reason)):
                throw VoiceNotificationError(reason)
            case .appLeft:
                guard hasStarted else { return .unavailable }
                startUnlessSpeaking()
            case .finished(let id):
                guard let current = attempt, current.id == id else { continue }
                try await current.task.value
                return .spoke
            }
        }
        attempt?.task.cancel()
        _ = await attempt?.task.result
        throw CancellationError()
    }

    /// Any failure here means there is no app to take turns with. That includes
    /// a peer that is not Voice, which must not decide what is heard.
    private static func connect(
        _ path: String?, appIdentity: NotificationAppIdentity?, wait: Bool
    ) async -> Int32? {
        try? await BlockingCall.run {
            guard let descriptor = try NotificationSocket.connect(path ?? NotificationSocket.path())
            else { return nil }
            do {
                try (appIdentity ?? .currentTeam()).verify(descriptor)
                try NotificationSocket.send(
                    NotificationRPCRequest.speechTurn(wait: wait), to: descriptor,
                    until: .now.advanced(by: .seconds(5)))
                return descriptor
            } catch {
                close(descriptor)
                throw error
            }
        }
    }

    private final class Connection: Sendable {
        private let descriptor: Int32
        private let isOpen = Mutex(true)

        init(descriptor: Int32) { self.descriptor = descriptor }

        /// Reads until either side ends the connection, then closes it.
        func read(
            onEvent: @escaping @Sendable (SpeechTurnEvent) -> Void,
            onEnd: @escaping @Sendable () -> Void
        ) {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                while let event = try? NotificationSocket.receive(
                    SpeechTurnEvent.self, from: descriptor,
                    until: .now.advanced(by: .seconds(365 * 86_400)))
                {
                    onEvent(event)
                }
                isOpen.withLock { isOpen in
                    isOpen = false
                    close(descriptor)
                }
                onEnd()
            }
        }

        /// Wakes the reader, which owns closing the descriptor.
        func end() {
            isOpen.withLock { isOpen in
                if isOpen { shutdown(descriptor, SHUT_RDWR) }
            }
        }
    }
}
