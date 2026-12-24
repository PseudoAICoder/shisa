import Darwin
import Foundation
import Synchronization

/// Runs a command and stops it when it does not end in time, so a system tool that hangs cannot hang the daemon.
public struct LimitedCommand: Sendable {
    public static let timedOut: Int32 = 124
    public static let notStarted: Int32 = 127

    private final class Result: Sendable {
        let value = Mutex<(status: Int32, output: String)?>(nil)
    }

    let executable: String
    let arguments: [String]
    let limit: TimeInterval

    /// The limit is shorter than the 20 seconds that launchd gives the daemon to stop.
    public init(executable: String, arguments: [String], limit: TimeInterval = 15) {
        self.executable = executable
        self.arguments = arguments
        self.limit = limit
    }

    /// The exit status, and standard output and standard error together.
    public func run() -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return (Self.notStarted, "cannot run \(executable): \(error.localizedDescription)")
        }
        let pid = process.processIdentifier
        let result = Result(), ended = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [process, pipe] in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            result.value.withLock { $0 = (process.terminationStatus, String(decoding: data, as: UTF8.self)) }
            ended.signal()
        }
        if ended.wait(timeout: .now() + limit) == .timedOut {
            kill(pid, SIGKILL)
            return (Self.timedOut, "\(executable) did not end in \(Int(limit.rounded(.up))) s")
        }
        return result.value.withLock { $0 } ?? (Self.timedOut, "")
    }
}
