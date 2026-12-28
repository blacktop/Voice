import CoreAudio
import Darwin
import Foundation
import Synchronization

/// Pauses the `say` commands that other programs run by themselves while the
/// microphone is open. They continue where they stopped, because only the
/// program that ran one could start it again.
public final class DirectSpeechHold: Sendable {
    private struct State {
        /// Changes whenever the microphone opens or closes.
        var period = 0
        var isMicrophoneOpen = false
        var holds: [pid_t: FileHandle] = [:]
    }

    private static let checkInterval = DispatchTimeInterval.milliseconds(100)

    private let queue = DispatchQueue(
        label: "io.blacktop.Voice.direct-speech", qos: .userInitiated)
    private let state = Mutex(State())
    private let speakingCommands: @Sendable () -> [pid_t]

    public convenience init() { self.init(speakingCommands: Self.speakingCommands) }

    init(speakingCommands: @escaping @Sendable () -> [pid_t]) {
        self.speakingCommands = speakingCommands
    }

    public func setMicrophoneOpen(_ isOpen: Bool) {
        let (period, released) = state.withLock { state in
            state.period += 1
            state.isMicrophoneOpen = isOpen
            let released = isOpen ? [] : Array(state.holds.values)
            if !isOpen { state.holds.removeAll() }
            return (state.period, released)
        }
        for hold in released { try? hold.close() }
        if isOpen { queue.async { self.holdNewCommands(during: period) } }
    }

    private func holdNewCommands(during period: Int) {
        guard isOpen(during: period) else { return }
        for command in speakingCommands() where !isHeld(command, during: period) {
            guard let hold = try? Self.hold(command) else { continue }
            let isStillOpen = state.withLock { state in
                guard state.period == period else { return false }
                state.holds[command] = hold
                return true
            }
            if !isStillOpen { try? hold.close() }
        }
        queue.asyncAfter(deadline: .now() + Self.checkInterval) {
            self.holdNewCommands(during: period)
        }
    }

    private func isOpen(during period: Int) -> Bool {
        state.withLock { $0.period == period && $0.isMicrophoneOpen }
    }

    /// Stops a command held earlier once more, because the helper that let it go
    /// after the previous dictation can be late. Doing so under the lock keeps
    /// it ahead of the end of this dictation.
    private func isHeld(_ command: pid_t, during period: Int) -> Bool {
        state.withLock { state in
            guard state.period == period, state.holds[command] != nil else { return false }
            kill(command, SIGSTOP)
            return true
        }
    }

    /// Stops `command` until the returned handle is closed. A helper does both,
    /// so the command also continues if Voice crashes or is killed.
    static func hold(_ command: pid_t) throws -> FileHandle {
        let helper = Process()
        let input = Pipe()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c", #"kill -STOP "$1"; read -r _; kill -CONT "$1""#, "sh", String(command),
        ]
        helper.standardInput = input
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        return input.fileHandleForWriting
    }

    /// The user's `say` commands that are making sound now, except those that
    /// Voice or voice-say started and will stop themselves.
    static func speakingCommands() -> [pid_t] {
        audioProcesses().compactMap { process in
            guard value(of: kAudioProcessPropertyIsRunningOutput, in: process, UInt32(0)) == 1,
                let command = value(of: kAudioProcessPropertyPID, in: process, pid_t(0)),
                path(of: command) == "/usr/bin/say",
                let info = info(about: command), info.pbi_uid == getuid()
            else { return nil }
            let parent = pid_t(info.pbi_ppid)
            let isOurs =
                parent == getpid()
                || path(of: parent).map { ($0 as NSString).lastPathComponent } == "voice-say"
            return isOurs ? nil : command
        }
    }

    private static func audioProcesses() -> [AudioObjectID] {
        var address = globalAddress(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else {
            return []
        }
        var processes = [AudioObjectID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr
        else { return [] }
        return Array(processes.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
    }

    private static func value<T: BitwiseCopyable>(
        of selector: AudioObjectPropertySelector, in process: AudioObjectID, _ initial: T
    ) -> T? {
        var address = globalAddress(selector)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func globalAddress(
        _ selector: AudioObjectPropertySelector
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func path(of process: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(process, &buffer, UInt32(buffer.count))
        return count > 0 ? String(decoding: buffer.prefix(Int(count)), as: UTF8.self) : nil
    }

    static func info(about process: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}
