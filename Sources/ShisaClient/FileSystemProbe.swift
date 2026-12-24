import Darwin
import Foundation
import ShisaCore
import ShisaFSProtocol

/// Whether the user turned the FSKit module on. No API of macOS tells it for a module of another developer, so the
/// probe mounts a `ProbeVolume` and unmounts it at once. macOS refuses the mount while the module is off.
public struct FileSystemProbe: Sendable {
    private static let prefix = "shisa-probe-"
    private static let unmountAttempts = 3
    private static let unmountPause: TimeInterval = 0.2
    private static let commandLimit: TimeInterval = 15
    private static let longestProbe = commandLimit + Double(unmountAttempts) * (commandLimit + unmountPause)
    static let leftoverAge = 2 * longestProbe

    let runner: any CommandRunner
    let parent: URL
    let now: @Sendable () -> Date

    public init() {
        self.init(runner: LimitedRunner(limit: Self.commandLimit))
    }

    init(runner: any CommandRunner, parent: URL = FileManager.default.temporaryDirectory, now: @escaping @Sendable () -> Date = { Date() }) {
        self.runner = runner
        self.parent = parent
        self.now = now
    }

    public enum Result: Equatable, Sendable {
        case on
        case off
        case unknown(String)
    }

    public func isOn() -> Bool { probe() == .on }

    public func probe() -> Result {
        removeLeftovers()
        let folder = parent.appending(path: Self.prefix + UUID().uuidString, directoryHint: .isDirectory)
        defer { remove(folder) }
        do {
            for empty in [source(in: folder), mountPoint(in: folder)] { try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true) }
        } catch {
            return .unknown("Shisa could not create the test mount folders: \(error.localizedDescription)")
        }
        let command = MountCommand(source: source(in: folder).path(percentEncoded: false), mountPoint: mountPoint(in: folder).path(percentEncoded: false))
        let result = runner.run(MountCommand.executable, command.arguments)
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else {
            if result.status == 69 && MountCommand.showsModuleOff(text) { return .off }
            return .unknown(text.isEmpty ? "The test mount exited with status \(result.status)." : text)
        }
        unmountTryingAgain(folder)
        return .on
    }

    private func unmountTryingAgain(_ folder: URL) {
        for _ in 1..<Self.unmountAttempts {
            if unmount(folder) { return }
            Thread.sleep(forTimeInterval: Self.unmountPause)
        }
        _ = unmount(folder)
    }

    private func unmount(_ folder: URL) -> Bool {
        runner.run("/sbin/umount", ["-f", mountPoint(in: folder).path(percentEncoded: false)]).status == 0
    }

    /// Removes what an earlier probe left because its unmount failed or the app ended.
    private func removeLeftovers() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix(Self.prefix) {
            let folder = parent.appending(path: name, directoryHint: .isDirectory)
            guard isLeftover(folder) else { continue }
            _ = unmount(folder)
            remove(folder)
        }
    }

    private func isLeftover(_ folder: URL) -> Bool {
        guard let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate else { return false }
        return now().timeIntervalSince(created) > Self.leftoverAge
    }

    private func source(in folder: URL) -> URL { folder.appending(path: ProbeVolume.folderName) }
    private func mountPoint(in folder: URL) -> URL { folder.appending(path: "mnt") }

    private func remove(_ folder: URL) {
        for empty in [source(in: folder), mountPoint(in: folder), folder] { rmdir(empty.path(percentEncoded: false)) }
    }
}

struct LimitedRunner: CommandRunner {
    let limit: TimeInterval

    func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        let result = LimitedCommand(executable: executable, arguments: arguments, limit: limit).run()
        return CommandResult(status: result.status, output: result.output)
    }
}
