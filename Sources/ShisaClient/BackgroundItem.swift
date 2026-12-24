import Darwin
import Foundation
import ShisaCore

struct CommandResult: Equatable {
    var status: Int32
    var output: String
}

protocol CommandRunner: Sendable {
    func run(_ executable: String, _ arguments: [String]) -> CommandResult
}

struct ProcessRunner: CommandRunner {
    func run(_ executable: String, _ arguments: [String]) -> CommandResult {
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
            return CommandResult(status: 127, output: "cannot run \(executable): \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

/// The daemon's background item, registered by the app with `SMAppService` (install spec 10.3 step 11). The CLI
/// starts the app's executable to read or change it, because only the app can call `SMAppService` for its agent.
struct BackgroundItem: Sendable {
    let layout: InstallLayout
    let app: String?
    let uid: uid_t
    let runner: any CommandRunner

    static func current(placement: InstallPlacement = .current()) -> BackgroundItem {
        BackgroundItem(layout: InstallLayout(), app: placement.app, uid: getuid(), runner: ProcessRunner())
    }

    var service: String { "gui/\(uid)/\(layout.agentLabel)" }

    /// The `SMAppService` status name that the app prints, or nil without an app bundle.
    func status() -> String? {
        guard let app else { return nil }
        let result = runner.run(app + "/" + AppBundle.appSuffix, ["--status"])
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "unknown (exit \(result.status))" : text
    }

    func unregister() -> Result<String, ClientError> {
        guard let app else { return .failure(.failure("no app bundle to unregister the background item with")) }
        let result = runner.run(app + "/" + AppBundle.appSuffix, ["--unregister"])
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else { return .failure(.failure("the app could not unregister the background item: \(text)")) }
        return .success(text)
    }

    func isLoaded() -> Bool {
        runner.run("/bin/launchctl", ["print", service]).status == 0
    }

    func bootOut() -> CommandResult {
        runner.run("/bin/launchctl", ["bootout", service])
    }
}
