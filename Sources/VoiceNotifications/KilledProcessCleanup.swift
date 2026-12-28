import Darwin
import Foundation

/// Cleans up on behalf of this process if it is killed. A killed process can
/// neither end the player it started, which would go on talking over whatever
/// Voice says or hears next, nor delete its private audio. A small shell waits
/// on a pipe that closes together with this process, and then does it.
final class KilledProcessCleanup: Sendable {
    private let input: FileHandle

    convenience init(ending player: pid_t) throws {
        try self.init(#"kill -KILL "$1""#, String(player))
    }

    convenience init(deleting directory: URL) throws {
        try self.init(#"rm -rf -- "$1""#, directory.path)
    }

    private init(_ command: String, _ argument: String) throws {
        let shell = Process()
        let pipe = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `read` fails at the end of the pipe and succeeds on a dismissal.
        shell.arguments = [
            "-c", "trap '' HUP INT TERM; read -r _ || \(command)", "sh", argument,
        ]
        shell.standardInput = pipe
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        input = pipe.fileHandleForWriting
        // Dismissing a shell that has already gone must not kill this process.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        try shell.run()
    }

    deinit { try? input.close() }

    /// Call once this process has cleaned up by itself.
    func dismiss() {
        try? input.write(contentsOf: Data("\n".utf8))
        try? input.close()
    }
}
