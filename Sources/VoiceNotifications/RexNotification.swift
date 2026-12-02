import AppKit
import Darwin
import Foundation

/// Full Rex IDs and a local server socket. Labels and abbreviated IDs are not
/// stable enough to retain in Notification Center.
public struct RexNotificationContext: Codable, Sendable, Equatable {
    public let session: String
    public let block: String
    public let server: String
    public let client: String?

    public init(session: String, block: String, server: String? = nil, client: String? = nil)
        throws
    {
        self.session = try Self.identifier(session, kind: "session")
        self.block = try Self.identifier(block, kind: "block")
        self.server = try Self.socketPath(server ?? Self.defaultServer)
        self.client = try client.map { try Self.identifier($0, kind: "client") }
    }

    static var defaultServer: String {
        NSHomeDirectory() + "/Library/Application Support/rex/server.sock"
    }

    public func validate() throws {
        let normalized = try Self(session: session, block: block, server: server, client: client)
        guard normalized == self else {
            throw VoiceNotificationError("Rex target IDs and socket must use their canonical form")
        }
    }

    /// The target the options name. A block from REX_BLOCK is an
    /// `InheritedRexBlock` instead, because Rex must confirm it.
    static func resolve(
        session: String?, block: String?, server: String?, client: String?,
        environment: [String: String]
    ) throws -> Self? {
        let session = session ?? environment["REX_SESSION"]
        guard session != nil || block != nil || server != nil || client != nil else { return nil }
        guard let session, let block else {
            throw VoiceNotificationError(
                "a Rex target requires both a full session ID and block ID")
        }
        return try Self(
            session: session, block: block, server: server ?? environment["REX_SERVER"],
            client: client ?? environment["REX_CLIENT"])
    }

    static func identifier(_ value: String, kind: String) throws -> String {
        let prefix = kind + ":"
        guard value.hasPrefix(prefix), value.utf8.count == prefix.utf8.count + 36,
            let uuid = UUID(uuidString: String(value.dropFirst(prefix.count)))
        else { throw VoiceNotificationError("Rex \(kind) must be a full \(kind):UUID identifier") }
        return prefix + uuid.uuidString.lowercased()
    }

    static func socketPath(_ value: String) throws -> String {
        let path: String
        if value.hasPrefix("/") {
            path = value
        } else if let url = URLComponents(string: value), url.scheme == "unix",
            url.host == nil || url.host == "", url.user == nil, url.password == nil,
            url.port == nil, url.query == nil, url.fragment == nil
        {
            path = url.path
        } else {
            throw VoiceNotificationError("Rex notifications require a local Unix socket path")
        }
        guard path.hasPrefix("/"), path.utf8.count <= 103,
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw VoiceNotificationError(
                "Rex socket must be an absolute local path of at most 103 bytes")
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

/// A block named by REX_BLOCK rather than an option. Rex sets only REX_BLOCK and
/// REX_SERVER, and a daemon or tmux server started in a Rex block keeps them
/// after it stops running there. Rex supplies the session and confirms that
/// this process runs in the block before it becomes a target.
struct InheritedRexBlock: Sendable, Equatable {
    let session: String?
    let block: String
    let server: String
    let client: String?

    init(session: String?, block: String, server: String?, client: String?) throws {
        self.session = try session.map {
            try RexNotificationContext.identifier($0, kind: "session")
        }
        self.block = try RexNotificationContext.identifier(block, kind: "block")
        self.server = try RexNotificationContext.socketPath(
            server ?? RexNotificationContext.defaultServer)
        self.client = try client.map { try RexNotificationContext.identifier($0, kind: "client") }
    }

    static func resolve(
        session: String?, block: String?, server: String?, client: String?,
        environment: [String: String]
    ) throws -> Self? {
        guard block == nil, let inherited = environment["REX_BLOCK"] else { return nil }
        return try Self(
            session: session ?? environment["REX_SESSION"], block: inherited,
            server: server ?? environment["REX_SERVER"],
            client: client ?? environment["REX_CLIENT"])
    }
}

/// Pins only the Rex host: session and block IDs outlive server restarts and
/// self-updates, while the server's instance and process change with each.
/// Targets saved by earlier versions also carry those, and decoding ignores them.
struct RexNotificationTarget: Codable, Sendable, Equatable {
    let context: RexNotificationContext
    let hostID: UUID
}

struct RexServerStatus: Decodable, Sendable {
    let hostID: UUID
    let pid: Int32

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id"
        case pid
    }
}

struct RexClient: Decodable, Sendable, Equatable {
    struct Info: Decodable, Sendable, Equatable {
        let kind: String?
        let platform: String?
    }
    struct Principal: Decodable, Sendable, Equatable {
        let kind: String
        let transport: String
        let uid: UInt32?
        let pid: Int32?
    }
    let clientID: String
    let info: Info?
    let principal: Principal
    let connectionState: String?
    let sessionIDs: [String]?

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case connectionState = "connection_state"
        case sessionIDs = "session_ids"
        case info, principal
    }
}

enum RexNotification {
    private static let bundleIdentifier = "com.superlogical.rex"

    static func capture(_ context: RexNotificationContext) async throws -> RexNotificationTarget {
        try await capture(context, control: RexControl(socket: context.server))
    }

    static func capture(_ context: RexNotificationContext, control: RexControl) async throws
        -> RexNotificationTarget
    {
        try context.validate()
        let status: RexServerStatus = try await control.call(.status, RexEmptyArguments())
        let session = try await find(context.block, scope: context.session, control: control)
        guard session == context.session else {
            throw VoiceNotificationError("the original Rex block is missing or detached")
        }
        return RexNotificationTarget(context: context, hostID: status.hostID)
    }

    /// The target an inherited block names, or nil when this process runs
    /// outside that block.
    static func confirm(_ inherited: InheritedRexBlock) async throws -> RexNotificationContext? {
        try await confirm(
            inherited, pid: getpid(), control: RexControl(socket: inherited.server),
            parent: parentProcess)
    }

    static func confirm(
        _ inherited: InheritedRexBlock, pid: Int32, control: RexControl,
        parent: (Int32) -> Int32?
    ) async throws -> RexNotificationContext? {
        var found = inherited.session
        if found == nil {
            // A full block ID in the scope names the session that holds it.
            found = try await find(inherited.block, scope: inherited.block, control: control)
        }
        guard let session = found else {
            throw VoiceNotificationError("the original Rex block is missing or detached")
        }
        let context = try RexNotificationContext(
            session: session, block: inherited.block, server: inherited.server,
            client: inherited.client)
        return try await runsInBlock(context, pid: pid, control: control, parent: parent)
            ? context : nil
    }

    static func runsInBlock(
        _ context: RexNotificationContext, pid: Int32, control: RexControl,
        parent: (Int32) -> Int32?
    ) async throws -> Bool {
        let process: RexBlockProcess = try await control.call(
            .blockMethod,
            RexBlockProcessArguments(sessionID: context.session, blockID: context.block))
        let root = process.child.pid
        guard root > 1 else { return false }
        var current = pid
        // The step limit bounds a cyclic or inconsistent process table.
        for _ in 0..<64 {
            if current == root { return true }
            guard current > 1, let next = parent(current) else { return false }
            current = next
        }
        return false
    }

    private static func parentProcess(_ pid: Int32) -> Int32? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(exactly: info.pbsi_ppid)
    }

    @MainActor
    static func activate(_ target: RexNotificationTarget) async throws {
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier
        ).filter { !$0.isTerminated }
        let applicationsByPID = Dictionary(
            applications.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first }
        )
        try await activate(
            target, control: RexControl(socket: target.context.server),
            localApplicationPIDs: Set(applicationsByPID.keys), process: TmuxProcessIdentity.read,
            raiseApplication: { identity in
                guard TmuxProcessIdentity.read(identity.pid) == identity,
                    let application = applicationsByPID[identity.pid], !application.isTerminated
                else { throw VoiceNotificationError("the selected Rex app is no longer running") }
                NSApp.yieldActivation(to: application)
                guard application.activate(options: []) else {
                    throw VoiceNotificationError(
                        "Rex accepted the target but could not be activated")
                }
            })
    }

    /// Opens the block wherever it is now, so a click still works after a Rex
    /// restart, a self-update, or a tab move to another session. The server
    /// process seen at the start must stay the same for the whole click. If the
    /// block has closed, Rex shows its last session and the click reports that.
    @MainActor
    static func activate(
        _ target: RexNotificationTarget, control: RexControl, localApplicationPIDs: Set<Int32>,
        process: @Sendable (Int32) -> TmuxProcessIdentity?,
        raiseApplication: (TmuxProcessIdentity) throws -> Void
    ) async throws {
        try target.context.validate()
        try Task.checkCancellation()
        let status: RexServerStatus = try await control.call(.status, RexEmptyArguments())
        guard status.hostID == target.hostID else {
            throw VoiceNotificationError("this notification came from another Rex host")
        }
        guard let server = process(status.pid) else {
            throw VoiceNotificationError("the local Rex server process could not be identified")
        }
        let (context, isOpen) = try await current(target.context, control: control)
        let clients: RexClientList = try await control.call(.clients, RexClientListArguments())
        let client = try selectClient(
            clients.clients, context: context, localPIDs: localApplicationPIDs, uid: getuid())
        guard let pid = client.principal.pid, let application = process(pid) else {
            throw VoiceNotificationError("the selected Rex app is no longer running")
        }
        let running = [server, application]
        try verify(running, process: process)
        var window: String?
        if isOpen {
            let _: RexRevision = try await control.call(
                .focusBlock, RexFocusArguments(sessionID: context.session, blockID: context.block))
            window = try await selectedWindow(context, control: control)
        }
        let pinnedClient = try RexNotificationContext(
            session: context.session, block: context.block, server: context.server,
            client: client.clientID)
        let currentClients: RexClientList = try await control.call(
            .clients, RexClientListArguments())
        _ = try selectClient(
            currentClients.clients, context: pinnedClient, localPIDs: [application.pid],
            uid: getuid())
        try verify(running, process: process)
        let performed: RexPerformed = try await control.call(
            .showSession,
            RexShowArguments(clientID: client.clientID, session: context.session, window: window))
        guard performed.performedBy == client.clientID else {
            throw VoiceNotificationError("Rex did not confirm the selected Mac client")
        }
        if let window, try await selectedWindow(context, control: control) != window {
            throw VoiceNotificationError("the Rex block moved while its notification was opening")
        }
        try verify(running, process: process)
        try raiseApplication(application)
        guard isOpen else {
            throw VoiceNotificationError(
                "the original Rex pane is closed, so Rex shows its last session instead")
        }
    }

    /// The block's context with the session that holds it now. A block that
    /// has closed keeps its last session, which must still exist.
    private static func current(_ context: RexNotificationContext, control: RexControl)
        async throws -> (context: RexNotificationContext, isOpen: Bool)
    {
        if let session = try await find(context.block, scope: context.block, control: control) {
            let moved = try RexNotificationContext(
                session: session, block: context.block, server: context.server,
                client: context.client)
            return (moved, true)
        }
        do {
            let _: RexSessionView = try await control.call(
                .view, RexSessionArguments(sessionID: context.session))
        } catch {
            throw VoiceNotificationError(
                "the original Rex pane is closed, and its last session could not be read: "
                    + error.localizedDescription)
        }
        return (context, false)
    }

    static func selectClient(
        _ clients: [RexClient], context: RexNotificationContext, localPIDs: Set<Int32>, uid: UInt32
    ) throws -> RexClient {
        let eligible = clients.filter {
            $0.info?.kind == "app" && $0.info?.platform == "macos"
                && $0.principal.kind == "peer" && $0.principal.transport == "unix"
                && $0.principal.uid == uid && $0.principal.pid.map(localPIDs.contains) == true
                && ($0.connectionState == nil || $0.connectionState == "connected")
                && (try? RexNotificationContext.identifier($0.clientID, kind: "client"))
                    == $0.clientID
        }
        let candidates: [RexClient]
        if let requested = context.client {
            candidates = eligible.filter { $0.clientID == requested }
        } else {
            let attached = eligible.filter { $0.sessionIDs?.contains(context.session) == true }
            candidates = attached.isEmpty ? eligible : attached
        }
        guard candidates.count == 1, let client = candidates.first else {
            throw VoiceNotificationError(
                candidates.isEmpty
                    ? "open the original Rex session in the Rex app on this Mac"
                    : "multiple local Rex clients match; pass --rex-client with a full client ID")
        }
        return client
    }

    private static func verify(
        _ running: [TmuxProcessIdentity], process: @Sendable (Int32) -> TmuxProcessIdentity?
    ) throws {
        try Task.checkCancellation()
        guard running.allSatisfy({ process($0.pid) == $0 }) else {
            throw VoiceNotificationError(
                "the Rex server or app restarted while the notification was opening")
        }
    }

    /// The session holding `block` in a window, searched within `scope`, or nil
    /// when Rex reports the block closed or outside any window.
    private static func find(_ block: String, scope: String, control: RexControl)
        async throws -> String?
    {
        let response: RexResolveResponse = try await control.call(
            .resolve, RexResolveArguments(session: scope, block: block))
        guard response.results.count == 1, let result = response.results.first else {
            throw VoiceNotificationError("Rex returned an invalid response to target.resolve")
        }
        if result.status == "not_found" { return nil }
        guard result.status == "resolved", let target = result.target, target.kind == "block",
            target.blockID == block, let session = target.sessionID,
            (try? RexNotificationContext.identifier(session, kind: "session")) == session
        else { throw VoiceNotificationError("the original Rex block is missing or detached") }
        guard let window = target.windowID else { return nil }
        guard (try? RexNotificationContext.identifier(window, kind: "window")) == window else {
            throw VoiceNotificationError("the original Rex block is missing or detached")
        }
        return session
    }

    private static func selectedWindow(_ context: RexNotificationContext, control: RexControl)
        async throws -> String
    {
        let view: RexSessionView = try await control.call(
            .view, RexSessionArguments(sessionID: context.session))
        guard view.sessionID == context.session, let active = view.activeWindowID,
            (try? RexNotificationContext.identifier(active, kind: "window")) == active,
            view.windows.contains(where: {
                $0.windowID == active && $0.focusedBlockID == context.block
            })
        else { throw VoiceNotificationError("Rex did not select the original block") }
        return active
    }
}

enum RexMethod: String, Sendable {
    case status = "server.status"
    case resolve = "target.resolve"
    case clients = "client.list"
    case focusBlock = "session.focus_block"
    case view = "session.view"
    case showSession = "client.perform"
    case blockMethod = "block.method"
}

struct RexControl: Sendable {
    let send: @Sendable (RexMethod, Data) async throws -> Data

    init(socket: String) throws {
        let command = try RexCommand(socket: socket)
        send = { method, arguments in try await command.run(method, arguments: arguments) }
    }

    init(send: @escaping @Sendable (RexMethod, Data) async throws -> Data) { self.send = send }

    func call<Arguments: Encodable & Sendable, Response: Decodable & Sendable>(
        _ method: RexMethod, _ arguments: Arguments
    ) async throws -> Response {
        try Task.checkCancellation()
        let body = try JSONEncoder().encode(arguments)
        let response = try await send(method, body)
        try Task.checkCancellation()
        do { return try JSONDecoder().decode(Response.self, from: response) } catch {
            throw VoiceNotificationError("Rex returned an invalid response to \(method.rawValue)")
        }
    }
}

private struct RexEmptyArguments: Encodable, Sendable {}
private struct RexClientListArguments: Encodable, Sendable { let kinds = ["app"] }
private struct RexClientList: Decodable, Sendable { let clients: [RexClient] }
private struct RexRevision: Decodable, Sendable { let revision: UInt64 }

private struct RexSessionArguments: Encodable, Sendable {
    let sessionID: String
    enum CodingKeys: String, CodingKey { case sessionID = "session_id" }
}

private struct RexFocusArguments: Encodable, Sendable {
    let sessionID: String
    let blockID: String
    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case blockID = "block_id"
    }
}

/// Asks only for the block's `process` method, which reports its terminal process.
private struct RexBlockProcessArguments: Encodable, Sendable {
    let sessionID: String
    let blockID: String
    let method = "process"
    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case blockID = "block_id"
        case method
    }
}

private struct RexBlockProcess: Decodable, Sendable {
    struct Child: Decodable, Sendable { let pid: Int32 }
    let child: Child
}

private struct RexResolveArguments: Encodable, Sendable {
    struct Scope: Encodable, Sendable { let session: String }
    let kinds = ["block"]
    let queries: [String]
    let scope: Scope
    init(session: String, block: String) {
        queries = [block]
        scope = Scope(session: session)
    }
}

private struct RexResolveResponse: Decodable, Sendable {
    struct Result: Decodable, Sendable {
        struct Target: Decodable, Sendable {
            let kind: String
            let sessionID: String?
            let blockID: String?
            let windowID: String?
            enum CodingKeys: String, CodingKey {
                case kind
                case sessionID = "session_id"
                case blockID = "block_id"
                case windowID = "window_id"
            }
        }
        let status: String
        let target: Target?
    }
    let results: [Result]
}

private struct RexSessionView: Decodable, Sendable {
    struct Window: Decodable, Sendable {
        let windowID: String
        let focusedBlockID: String?
        enum CodingKeys: String, CodingKey {
            case windowID = "window_id"
            case focusedBlockID = "focused_block_id"
        }
    }
    let sessionID: String
    let activeWindowID: String?
    let windows: [Window]
    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case activeWindowID = "active_window_id"
        case windows
    }
}

private struct RexShowArguments: Encodable, Sendable {
    /// Without a window, Rex shows the session's own active tab.
    struct Arguments: Encodable, Sendable {
        let sessionID: String
        let windowID: String?
        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case windowID = "window_id"
        }
    }
    let clientID: String
    let action = "session.select"
    let args: Arguments
    let timeoutMilliseconds = 2000
    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case action, args
        case timeoutMilliseconds = "timeout_ms"
    }
    init(clientID: String, session: String, window: String?) {
        self.clientID = clientID
        args = Arguments(sessionID: session, windowID: window)
    }
}

private struct RexPerformed: Decodable, Sendable {
    let performedBy: String
    enum CodingKeys: String, CodingKey { case performedBy = "performed_by" }
}
