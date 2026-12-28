import ArgumentParser
import Foundation
import Synchronization
import VoiceMLX
import VoiceNotifications

struct VoiceSayNotificationOptions: ParsableArguments {
    @Flag(help: "Post a native notification when this invocation acquires the speech lock.")
    var notify = false
    @Option(help: "Notification title (default: Voice).") var notifyTitle: String?
    @Option(help: "Notification subtitle.") var notifySubtitle: String?
    @Option(help: "Notification body (default: a bounded preview of the speech).")
    var notifyMessage: String?
    @Option(help: "Notification replacement group (default: voice-say and the pane ID).")
    var notifyGroup: String?
    @Option(help: "Notification tmux pane (default: TMUX_PANE).") var notifyPane: String?
    @Flag(help: "Omit the notification's tmux click target.") var notifyNoPane = false
    @Option(help: "Notification tmux socket.", completion: .file()) var notifyTmuxSocket: String?
    @Option(help: "Absolute local project directory to focus in Zed.", completion: .directory)
    var notifyZedProject: String?
    @Option(help: "Full notification Rex session ID (default: REX_SESSION or REX_BLOCK's session).")
    var notifyRexSession: String?
    @Option(help: "Full notification Rex block ID (default: REX_BLOCK).")
    var notifyRexBlock: String?
    @Option(help: "Local Rex Unix socket (default: REX_SERVER).", completion: .file())
    var notifyRexServer: String?
    @Flag(help: "Omit the notification's native Rex click target.") var notifyNoRex = false
    @Flag(help: "Also send the notification through ntfy.") var notifyPush = false

    mutating func validate() throws {
        try validate(environment: ProcessInfo.processInfo.environment)
    }

    func validate(environment: [String: String]) throws {
        if notifyPane != nil, notifyNoPane {
            throw ValidationError("choose --notify-pane or --notify-no-pane")
        }
        let explicitRex = notifyRexSession != nil || notifyRexBlock != nil || notifyRexServer != nil
        if explicitRex, notifyNoRex {
            throw ValidationError("choose a Rex target or --notify-no-rex")
        }
        if explicitRex, notifyPane != nil || notifyTmuxSocket != nil || notifyZedProject != nil {
            throw ValidationError(
                "choose a Rex target or the --notify-pane/--notify-zed-project target")
        }
        if !notify,
            notifyTitle != nil || notifySubtitle != nil || notifyMessage != nil
                || notifyGroup != nil || notifyPane != nil || notifyNoPane
                || notifyTmuxSocket != nil || notifyZedProject != nil || notifyPush
                || notifyRexSession != nil || notifyRexBlock != nil || notifyRexServer != nil
                || notifyNoRex
        {
            throw ValidationError("notification options require --notify")
        }
        do {
            _ = try message(previewParts: ["preview"], environment: environment)
        } catch {
            throw ValidationError(error.localizedDescription)
        }
    }

    func message(previewParts: some Collection<String>, environment: [String: String]) throws
        -> NotificationMessage?
    {
        try context(environment: environment).map {
            try message(context: $0, previewParts: previewParts)
        }
    }

    func context(environment: [String: String]) throws -> NotificationContext? {
        guard notify else { return nil }
        return try NotificationContext(
            pane: notifyPane, noPane: notifyNoPane, tmuxSocket: notifyTmuxSocket,
            zedProject: notifyZedProject, rexSession: notifyRexSession, rexBlock: notifyRexBlock,
            rexServer: notifyRexServer, noRex: notifyNoRex,
            push: notifyPush, environment: environment)
    }

    func message(context: NotificationContext, previewParts: some Collection<String>) throws
        -> NotificationMessage
    {
        let preview = notifyMessage ?? NotificationMessage.preview(parts: previewParts)
        let details = try NotificationDetails.encodeIfFits(parts: previewParts)
        return try context.message(
            title: notifyTitle ?? "Voice", subtitle: notifySubtitle,
            message: preview,
            group: notifyGroup ?? "voice-say:\(context.pane ?? context.rex?.block ?? "global")",
            details: details)
    }
}

enum VoiceSayNotificationFlow {
    /// `turn` may run its body again when a dictation interrupts the speech.
    static func run(
        message: NotificationMessage?, at lockURL: URL = SpeechLock.defaultURL,
        whenBusy: SpeechLock.Contention, onContended: @escaping @Sendable () -> Void = {},
        turn: (_ body: @escaping @Sendable () async throws -> Void) async throws -> Void = {
            try await $0()
        },
        report: (String) -> Void,
        post: @escaping @Sendable (NotificationMessage) async throws -> NotificationRPCResponse,
        speak: @escaping @Sendable () async throws -> Void
    ) async throws {
        let delivery = Mutex<Task<NotificationRPCResponse, any Error>?>(nil)
        var speechFailure: (any Error)?
        do {
            try await turn {
                try await SpeechLock.withLock(
                    at: lockURL, whenBusy: whenBusy, onContended: onContended
                ) {
                    try Task.checkCancellation()
                    delivery.withLock { delivery in
                        // Speech that starts over is not announced again.
                        guard let message, delivery == nil else { return }
                        delivery = Task { try await post(message) }
                    }
                    try await speak()
                }
            }
        } catch { speechFailure = error }

        // The result is still observed, but network delivery cannot delay speech
        // or retain the speech lock after playback finishes.
        var deliveryFailure: VoiceNotificationError?
        if let delivery = delivery.withLock({ $0 }) {
            do { try await delivery.value.check() } catch {
                let failure = VoiceNotificationError(
                    "notification failed: \(error.localizedDescription)")
                report(failure.localizedDescription)
                deliveryFailure = failure
            }
        }
        if let speechFailure { throw speechFailure }
        if let deliveryFailure { throw deliveryFailure }
    }
}
