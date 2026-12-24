import CryptoKit
import Darwin
import Foundation
import ShisaCore
import Testing

// Use internal-only/scripts/integration-vm.sh to run these tests: it runs them in a virtual machine and turns the Debug FSKit module on
// there. A run on this Mac needs the owner to turn "Shisa Debug FS" on in System Settings, so it also needs
// SHISA_INTEGRATION_ON_THIS_MAC=1. Only the iCloud Drive test needs such a run.
let integrationOnThisMac = ProcessInfo.processInfo.environment["SHISA_INTEGRATION_ON_THIS_MAC"] == "1"
let integrationEnabled = ProcessInfo.processInfo.environment["SHISA_INTEGRATION"] == "1"

final class BundleMarker {}

struct HarnessError: Error, CustomStringConvertible {
    let description: String
}

struct CommandResult: Sendable {
    var status: Int32
    var stdout: String
    var stderr: String
}

enum Command {
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil, stdin: Data? = nil,
                    timeout: TimeInterval = 120) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let scratch = FileManager.default.temporaryDirectory.appending(path: "shisa-it-cmd-\(UUID().uuidString)")
        let out = scratch.appendingPathExtension("out")
        let err = scratch.appendingPathExtension("err")
        FileManager.default.createFile(atPath: out.path(percentEncoded: false), contents: nil)
        FileManager.default.createFile(atPath: err.path(percentEncoded: false), contents: nil)
        defer {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: err)
        }
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        let input = stdin.map { _ in Pipe() }
        process.standardInput = input ?? FileHandle.nullDevice
        try process.run()
        if let input, let stdin {
            input.fileHandleForWriting.write(stdin)
            try input.fileHandleForWriting.close()
        }
        guard Harness.poll(timeout: timeout, { !process.isRunning }) else {
            kill(process.processIdentifier, SIGKILL)
            throw HarnessError(description: "\(executable) \(arguments) did not finish in \(timeout) s")
        }
        return CommandResult(status: process.terminationStatus,
                             stdout: (try? String(contentsOf: out, encoding: .utf8)) ?? "",
                             stderr: (try? String(contentsOf: err, encoding: .utf8)) ?? "")
    }
}

enum Launchctl {
    static func run(_ arguments: [String]) -> CommandResult {
        (try? Command.run("/bin/launchctl", arguments, timeout: 60)) ?? CommandResult(status: 127, stdout: "", stderr: "launchctl did not run")
    }

    static func getenv(_ name: String) -> String {
        run(["getenv", name]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Harness {
    static func mountedPaths() -> [String] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var buffer = [Darwin.statfs](repeating: Darwin.statfs(), count: Int(count) + 8)
        let filled = buffer.withUnsafeMutableBufferPointer { pointer in
            getfsstat(pointer.baseAddress, Int32(pointer.count * MemoryLayout<Darwin.statfs>.stride), MNT_NOWAIT)
        }
        guard filled > 0 else { return [] }
        return buffer.prefix(Int(filled)).map { entry in
            var name = entry.f_mntonname
            return withUnsafeBytes(of: &name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    static func poll(timeout: TimeInterval, interval: useconds_t = 20_000, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            usleep(interval)
        }
        return true
    }

    static func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: body()) }
        }
    }

    static func resolved(_ url: URL) throws -> URL {
        guard let pointer = realpath(url.path(percentEncoded: false), nil) else { throw POSIXError(.ENOENT) }
        defer { free(pointer) }
        return URL(filePath: String(cString: pointer), directoryHint: .isDirectory)
    }

    static func executablePath(pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard filled > 0 else { return [] }
        return pids.prefix(Int(filled)).filter { $0 > 0 }
    }

    static func debugModuleProcesses() -> [pid_t] {
        let suffix = "/" + ModuleRegistration.bundleSuffix + "/Contents/MacOS/ShisaFS"
        return allPIDs().filter { pid in
            guard let path = executablePath(pid: pid), path.hasSuffix(suffix) else { return false }
            let info = String(path.dropLast("/Contents/MacOS/ShisaFS".count)) + "/Contents/Info.plist"
            return NSDictionary(contentsOfFile: info)?["CFBundleIdentifier"] as? String == DebugApp.identity.fileSystemModule
        }
    }
}

enum DebugApp {
    struct Selection: Sendable {
        let app: URL
        let signingConfig: URL?
    }

    static let repository = ProcessInfo.processInfo.environment["SHISA_INTEGRATION_ROOT"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        ?? URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let selection = Result {
        if let override = ProcessInfo.processInfo.environment["SHISA_APP"] {
            guard !override.isEmpty else { throw HarnessError(description: "SHISA_APP is empty") }
            return Selection(app: URL(filePath: override, directoryHint: .isDirectory), signingConfig: nil)
        }
        let script = #"""
            root=$1
            build_flavor=debug
            . "$root/tools/build/helpers/signing-config.sh"
            printf '%s\0%s\0' "$derived_data/debug/Build/Products/Debug/Shisa.app" "$signing_config"
            """#
        let result = try Command.run("/bin/sh", ["-ec", script, "select-debug-app", repository.path(percentEncoded: false)])
        let fields = result.stdout.split(separator: "\0").map(String.init)
        guard result.status == 0, fields.count == 2 else {
            throw HarnessError(description: "cannot select the Debug app: \(result.stderr)")
        }
        return Selection(app: URL(filePath: fields[0], directoryHint: .isDirectory), signingConfig: URL(filePath: fields[1]))
    }

    static var app: URL {
        switch selection {
        case .success(let selected): return selected.app
        case .failure(let error): preconditionFailure("\(error)")
        }
    }

    static let selectedIdentity = (try? selection.get()).flatMap {
        BuildIdentity(flavor: .debug, bundleInfo: Bundle(url: $0.app)?.infoDictionary)
    }
    static var identity: BuildIdentity {
        guard let selectedIdentity else { preconditionFailure("Missing Debug app identity at \(appPath)") }
        return selectedIdentity
    }

    static let selectedEpochs: SecurityEpochs? = {
        guard let selected = try? selection.get() else { return nil }
        let appPath = selected.app.path(percentEncoded: false).trimmingSuffix("/")
        guard case .valid(let appEpochs) = SecurityEpochs.of(bundle: appPath),
              case .valid(let daemonEpochs) = SecurityEpochs.of(bundle: appPath + "/" + AppBundle.daemonBundleSuffix),
              appEpochs.current == daemonEpochs.current else { return nil }
        return daemonEpochs
    }()
    static var epochs: SecurityEpochs {
        guard let selectedEpochs else { preconditionFailure("Missing or inconsistent Debug app epochs at \(appPath)") }
        return selectedEpochs
    }

    static var appPath: String { app.path(percentEncoded: false).trimmingSuffix("/") }
    static var appExecutable: String { appPath + "/" + AppBundle.appSuffix }
    static var cli: String { appPath + "/" + AppBundle.cliSuffix }
    static var daemonExecutable: String { appPath + "/" + AppBundle.daemonSuffix }
    static var module: String { appPath + "/" + ModuleRegistration.bundleSuffix }
    static var domain: String { "gui/\(getuid())" }
    static var service: String { "\(domain)/\(identity.daemon)" }

    static var testTool: String {
        Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appending(path: "shisa-testvault").path(percentEncoded: false)
    }

    static func app(_ argument: String) -> CommandResult {
        (try? Command.run(appExecutable, [argument])) ?? CommandResult(status: 127, stdout: "", stderr: "cannot run the app")
    }

    private static var printed: String { Launchctl.run(["print", service]).stdout }

    static func value(_ key: String, in text: String) -> String? {
        for line in text.split(separator: "\n") where line.hasPrefix("\t") && !line.hasPrefix("\t\t") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(key + " = ") { return String(trimmed.dropFirst(key.count + 3)) }
        }
        return nil
    }

    static var isLoaded: Bool { Launchctl.run(["print", service]).status == 0 }
    static var pid: pid_t { value("pid", in: printed).flatMap { pid_t($0) } ?? 0 }
    static var lastExitCode: String? { value("last exit code", in: printed) }
    static var hasExited: Bool { lastExitCode.map { $0 != "(never exited)" } ?? false }
}

struct BuildStamp: Decodable {
    let schema: Int
    let sources: String
    let configuration: String
    let team: String
    let bundleID: String
    let epoch: Int
    let previousEpoch: Int?
    let overrides: [String]

    static func currentDigest(signingConfig: URL) throws -> String {
        let root = DebugApp.repository
        let script = root.appending(path: "tools/build/helpers/build-stamp.py")
        let result = try Command.run("/usr/bin/env", [
            "python3", script.path(percentEncoded: false), "snapshot",
            root.path(percentEncoded: false), signingConfig.path(percentEncoded: false),
        ])
        let digest = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, digest.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
            throw HarnessError(description: "cannot compute the source digest: \(result.stderr)")
        }
        return digest
    }

    static func check() throws {
        let selected = try DebugApp.selection.get()
        guard let signingConfig = selected.signingConfig else { return }
        let file = URL(filePath: DebugApp.appPath + ".sources")
        guard let data = try? Data(contentsOf: file),
              let stamp = try? JSONDecoder().decode(Self.self, from: data),
              stamp.schema == 1 else {
            throw HarnessError(description: "no valid build stamp at \(file.path); run tools/build/build.sh")
        }
        let current = try currentDigest(signingConfig: signingConfig)
        guard stamp.sources == current else {
            throw HarnessError(description: "the Debug app at \(DebugApp.appPath) is older than the sources or signing config; run tools/build/build.sh")
        }
        guard stamp.configuration == "Debug", stamp.team == DebugApp.identity.team,
              stamp.bundleID + ".debug" == DebugApp.identity.app,
              stamp.epoch == DebugApp.epochs.current, stamp.previousEpoch == DebugApp.epochs.previous else {
            throw HarnessError(description: "the Debug app at \(DebugApp.appPath) does not match its build stamp; run tools/build/build.sh")
        }
        guard stamp.overrides.isEmpty else {
            throw HarnessError(description: "the Debug app was built with \(stamp.overrides.joined(separator: ", ")); run tools/build/build.sh without overrides")
        }
    }
}

/// The "Shisa Debug FS" switch in System Settings. FSKit keeps the identifiers of the modules that are on in
/// `enabledModules.plist` of its settings group container; a mount attempt stays the final check.
enum ModuleSwitch {
    static var settings: URL {
        URL(filePath: NSHomeDirectory()).appending(path: "Library/Group Containers/group.com.apple.fskit.settings/enabledModules.plist")
    }

    static var isOn: Bool? {
        guard let data = try? Data(contentsOf: settings),
              let modules = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else { return nil }
        return modules.contains(DebugApp.identity.fileSystemModule)
    }

    static var advice: String {
        "\"\(DebugApp.identity.fileSystemDisplayName)\" is turned off (module copy \(DebugApp.module)): the owner must turn it on in System Settings > General > Login Items & Extensions > File System Extensions, then run the tests again"
    }
}

/// The registered copies of the Debug module. FSKit turns a module off when one of its copies is registered after a
/// time with no registered copy (install spec 6.8), and a rebuild (`lsregister -f`) can drop the registration of
/// the build copy. So between runs a hold copy in `build/integration-hold` is registered next to the build copy. While
/// tests mount, only the build copy is registered, because the daemon refuses a module that runs from another copy;
/// copies of other checkouts and of an installed Debug app are unregistered then too, and their files stay.
/// A copy goes only when the copy that stays meets the rule that the daemon uses for the hold copy of an update
/// (`HoldRelease`): the same registration UUID for `HoldRelease.quietSeconds`. The harness keeps the last UUID that it
/// saw for the build copy, and when, so a run without a rebuild in between does not wait again.
enum ModuleCopies {
    static var holdFolder: URL {
        let folder = DebugApp.repository.appending(path: "build/integration-hold", directoryHint: .isDirectory)
        return DebugApp.identity.isContributor ? folder.appending(path: DebugApp.identity.app, directoryHint: .isDirectory) : folder
    }
    static var holdApp: String { holdFolder.appending(path: "Shisa.app").path(percentEncoded: false).trimmingSuffix("/") }
    static var observationFile: URL { holdFolder.appending(path: "build-copy.json") }

    struct Observation: Codable {
        var uuid: String
        var since: Date
    }

    static func listing() -> [ModuleCopy] {
        let bundleID = DebugApp.identity.fileSystemModule
        let output = (try? Command.run(ModuleRegistration.pluginkit, ModuleRegistration.allArguments(bundleID: bundleID), timeout: 60))?.stdout ?? ""
        return ModuleRegistration.parse(verboseOutput: output, bundleID: bundleID)
    }

    static func resolved(_ app: String) -> String {
        (try? Harness.resolved(URL(filePath: app)))?.path(percentEncoded: false).trimmingSuffix("/") ?? app
    }

    static func copy(of app: String) -> ModuleCopy? {
        let path = resolved(app) + "/" + ModuleRegistration.bundleSuffix
        return listing().first { $0.path == path }
    }

    static func isListed(_ app: String) -> Bool { copy(of: app) != nil }

    static func register(_ app: String) {
        for command in ModuleRegistration.registrationCommands(app: resolved(app)) {
            _ = try? Command.run(command.executable, command.arguments, timeout: 60)
        }
    }

    static func unregister(_ app: String) {
        for command in ModuleRegistration.unregistrationCommands(app: resolved(app)) {
            _ = try? Command.run(command.executable, command.arguments, timeout: 60)
        }
    }

    /// Makes `app` the one registered copy: registers it when pluginkit does not list it, and removes every other copy
    /// once the registration of `app` is quiet. The files of the hold copy go too; those of other copies stay.
    static func keepOnly(_ app: String, timeout: TimeInterval = 120) throws {
        if !isListed(app) { register(app) }
        try requireListed(app)
        if isBuild(app), let uuid = copy(of: app)?.uuid { record(uuid: uuid) }
        let path = resolved(app) + "/" + ModuleRegistration.bundleSuffix
        guard listing().contains(where: { $0.path != path }) else { return }
        try waitUntilQuiet(app, timeout: timeout)
        let hold = resolved(holdApp)
        for other in listing() where other.path != path {
            guard let otherApp = other.app else { continue }
            unregister(otherApp)
            if otherApp == hold || otherApp.hasPrefix(resolved(holdFolder.path(percentEncoded: false)) + "/") {
                try? FileManager.default.removeItem(atPath: otherApp)
            }
        }
    }

    /// Registers a copy of the Debug app in the hold folder next to `app`. Adding a copy needs no wait.
    static func engageHold() throws {
        if !FileManager.default.fileExists(atPath: holdApp + "/" + ModuleRegistration.bundleSuffix) {
            try FileManager.default.createDirectory(at: holdFolder, withIntermediateDirectories: true)
            let copied = try Command.run("/usr/bin/ditto", [DebugApp.appPath, holdApp])
            guard copied.status == 0 else { throw HarnessError(description: "cannot copy \(DebugApp.appPath) to \(holdApp): \(copied.stderr)") }
        }
        if !isListed(holdApp) { register(holdApp) }
        try requireListed(holdApp)
    }

    static func requireListed(_ app: String) throws {
        guard Harness.poll(timeout: 30, { isListed(app) }) else {
            throw HarnessError(description: "pluginkit does not list the module of \(app)")
        }
    }

    static func waitUntilQuiet(_ app: String, timeout: TimeInterval) throws {
        let build = isBuild(app)
        var release = HoldRelease()
        if build, let earlier = try? JSONDecoder().decode(Observation.self, from: Data(contentsOf: observationFile)) {
            let seen = ModuleCopy(identifier: DebugApp.identity.fileSystemModule, version: "", path: resolved(app) + "/" + ModuleRegistration.bundleSuffix,
                                  uuid: earlier.uuid)
            _ = release.step(installerRunning: false, installed: seen, now: earlier.since.timeIntervalSinceReferenceDate)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = copy(of: app)
            switch release.step(installerRunning: false, installed: current, now: Date().timeIntervalSinceReferenceDate) {
            case .remove:
                return
            case .registerInstalled:
                register(app)
            case .wait:
                if build, let uuid = current?.uuid { record(uuid: uuid) }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        throw HarnessError(description: "the registration of \(app) did not stay the same for \(Int(HoldRelease.quietSeconds)) s within \(Int(timeout)) s")
    }

    static func isBuild(_ app: String) -> Bool { resolved(app) == resolved(DebugApp.appPath) }

    static func record(uuid: String) {
        if let earlier = try? JSONDecoder().decode(Observation.self, from: Data(contentsOf: observationFile)), earlier.uuid == uuid { return }
        try? FileManager.default.createDirectory(at: holdFolder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Observation(uuid: uuid, since: Date())).write(to: observationFile, options: .atomic)
    }
}

enum DaemonLog {
    static func since(_ start: Date) -> String {
        Session.shared.log?.text(since: start) ?? ""
    }

    static func waitFor(_ text: String, since start: Date, timeout: TimeInterval = 15) -> Bool {
        Harness.poll(timeout: timeout, interval: 100_000) { since(start).contains(text) }
    }
}

/// One `log stream` of the daemon's subsystem for the whole run, written to `daemon.log` in the work folder, so a test
/// reads the daemon's log from a file instead of running `log show` again and again.
final class DaemonLogStream: @unchecked Sendable {
    static let timestampLength = "yyyy-MM-dd HH:mm:ss.SSS".count

    let file: URL
    private let process = Process()

    init(file: URL) throws {
        self.file = file
        FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
        process.executableURL = URL(filePath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "compact", "--predicate", "subsystem == \"\(DebugApp.identity.daemon)\""]
        process.standardOutput = try FileHandle(forWritingTo: file)
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        guard Harness.poll(timeout: 10, { !((try? String(contentsOf: file, encoding: .utf8)) ?? "").isEmpty }) else {
            stop()
            throw HarnessError(description: "log stream did not start")
        }
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
    }

    func text(since start: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let from = start.addingTimeInterval(-1)
        var keep = false
        var lines: [Substring] = []
        for line in ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n") {
            if line.count >= Self.timestampLength, let time = formatter.date(from: String(line.prefix(Self.timestampLength))) {
                keep = time >= from
            }
            if keep { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }
}

/// The time of each phase of each test, as tab-separated lines (test, phase, start offset in the run, seconds), in
/// `build/integration-timings.tsv`. A run replaces the file of the run before it.
final class PhaseTimings: @unchecked Sendable {
    static var file: URL { DebugApp.repository.appending(path: "build/integration-timings.tsv") }

    private let lock = NSLock()
    private let start = Date()
    private var lines = ["test\tphase\tat\tseconds"]

    func measure<T>(_ phase: String, _ body: () throws -> T) rethrows -> T {
        let begin = Date()
        defer { record(phase, from: begin) }
        return try body()
    }

    func record(_ phase: String, from begin: Date) {
        let test = Test.current?.name ?? "run"
        let line = String(format: "%@\t%@\t%.2f\t%.2f", test, phase, begin.timeIntervalSince(start), Date().timeIntervalSince(begin))
        lock.withLock { lines.append(line) }
    }

    func write() {
        let text = lock.withLock { lines.joined(separator: "\n") + "\n" }
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: Self.file, options: .atomic)
    }
}

struct TestVaultDirectory {
    private static let markerName = "integration-test-vault"
    let url: URL

    private var path: String { url.path(percentEncoded: false).trimmingSuffix("/") }
    private var marker: URL { url.appending(path: Self.markerName) }

    func isMarked() throws -> Bool {
        let reader = FileStatusReader()
        guard let status = reader.status(path) else { return false }
        guard status.kind == .directory, status.owner == getuid(),
              let markerStatus = reader.status(marker.path(percentEncoded: false)),
              markerStatus.kind == .file, markerStatus.owner == getuid() else {
            throw HarnessError(description: "The integration tests require a test marker before using \(path).")
        }
        return true
    }

    func create() throws {
        if try isMarked() { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard mkdir(path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try Data().write(to: marker, options: .withoutOverwriting)
        } catch {
            _ = rmdir(path)
            throw error
        }
    }

    func remove() throws {
        if try isMarked() { try FileManager.default.removeItem(at: url) }
    }
}

final class Session: @unchecked Sendable {
    static let shared = Session()

    var paths: VaultPaths {
        VaultPaths(home: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory), identity: DebugApp.identity)
    }
    private(set) var work = URL(filePath: "/nonexistent")
    private(set) var moduleTurnedOff = false
    private(set) var log: DaemonLogStream?
    private(set) var timings = PhaseTimings()

    var keyFile: URL { work.appending(path: "device.key") }
    var approvalFile: URL { work.appending(path: "approval") }
    var secretItems: URL { TestItems.directory(forDeviceKeyFile: keyFile) }
    var mountPath: String {
        let parent = (try? Harness.resolved(paths.mountPoint.deletingLastPathComponent()))?.path(percentEncoded: false).trimmingSuffix("/")
            ?? paths.mountPoint.deletingLastPathComponent().path(percentEncoded: false).trimmingSuffix("/")
        return parent + "/" + paths.mountPoint.lastPathComponent
    }

    var isMounted: Bool { Harness.mountedPaths().contains(mountPath) }

    private var support: TestVaultDirectory { TestVaultDirectory(url: paths.supportDirectory) }
    private var mountRoot: TestVaultDirectory { TestVaultDirectory(url: paths.mountPoint.deletingLastPathComponent()) }

    func checkPreconditions() throws {
        guard integrationOnThisMac else {
            throw HarnessError(description: "run the integration tests in a virtual machine and set SHISA_INTEGRATION_ON_THIS_MAC=1")
        }
        _ = try DebugApp.selection.get()
        guard FileManager.default.isExecutableFile(atPath: DebugApp.appExecutable), FileManager.default.isExecutableFile(atPath: DebugApp.cli) else {
            throw HarnessError(description: "no Debug app at \(DebugApp.appPath): run tools/build/build.sh first")
        }
        guard DebugApp.selectedIdentity != nil, DebugApp.selectedEpochs != nil else {
            throw HarnessError(description: "missing or invalid Debug app identity or epochs at \(DebugApp.appPath)")
        }
        guard FileManager.default.isExecutableFile(atPath: DebugApp.testTool) else {
            throw HarnessError(description: "no shisa-testvault next to the tests at \(DebugApp.testTool)")
        }
        try BuildStamp.check()
        _ = try support.isMarked()
        _ = try mountRoot.isMarked()
        guard !isMounted else {
            throw HarnessError(description: "Unmount \(mountPath) before running the integration tests.")
        }
        if DebugApp.isLoaded {
            let pid = DebugApp.pid
            let program = pid > 0 ? Harness.executablePath(pid: pid) : nil
            guard program == DebugApp.daemonExecutable else {
                throw HarnessError(description: "another Debug copy is registered (\(program ?? "not running, program unknown")); wait until it is unregistered and run the tests again")
            }
        }
    }

    func setUp() throws {
        work = try Harness.resolved(URL(filePath: "/tmp")).appending(path: "shisa-it.\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        timings = PhaseTimings()
        log = try DaemonLogStream(file: work.appending(path: "daemon.log"))
        try setApproval("approve")
        _ = Launchctl.run(["setenv", "SHISA_TEST_DEVICE_KEY", keyFile.path(percentEncoded: false)])
        _ = Launchctl.run(["setenv", "SHISA_TEST_APPROVE", "file:" + approvalFile.path(percentEncoded: false)])
        _ = Launchctl.run(["bootout", DebugApp.service])
        _ = Harness.poll(timeout: 30) { !DebugApp.isLoaded }
        try timings.measure("module copies") { try ModuleCopies.keepOnly(DebugApp.appPath) }
        try wipeVault()
        try markVault()
        let kept = ModuleCopies.copy(of: DebugApp.appPath)?.uuid
        let registered = DebugApp.app("--register")
        guard registered.status == 0 else { throw HarnessError(description: "register failed: \(registered.stderr)") }
        guard ModuleCopies.copy(of: DebugApp.appPath)?.uuid == kept else {
            throw HarnessError(description: "--register registered the module of \(DebugApp.appPath) again although pluginkit listed it: \(registered.stdout)")
        }
        guard Harness.poll(timeout: 30, { DebugApp.pid > 0 }) else {
            throw HarnessError(description: "launchd did not start the daemon: \(Launchctl.run(["print", DebugApp.service]).stdout)")
        }
        if ModuleSwitch.isOn == false { throw HarnessError(description: ModuleSwitch.advice) }
    }

    func recordModuleTurnedOff() {
        moduleTurnedOff = true
    }

    func tearDown() {
        let unregistered = DebugApp.app("--unregister-agent")
        if unregistered.status != 0 { _ = Launchctl.run(["bootout", DebugApp.service]) }
        if !Harness.poll(timeout: 30, { !DebugApp.isLoaded }) { Issue.record("the daemon is still loaded after --unregister-agent") }
        _ = Harness.poll(timeout: 30) { !isMounted }
        _ = Launchctl.run(["unsetenv", "SHISA_TEST_DEVICE_KEY"])
        _ = Launchctl.run(["unsetenv", "SHISA_TEST_APPROVE"])
        for name in ["SHISA_TEST_DEVICE_KEY", "SHISA_TEST_APPROVE"] where !Launchctl.getenv(name).isEmpty {
            Issue.record("launchctl getenv \(name) is not empty after the run")
        }
        do { try wipeVault() } catch { Issue.record("\(error)") }
        log?.stop()
        log = nil
        try? FileManager.default.removeItem(at: work)
        do { try timings.measure("module copies") { try keepModuleBetweenRuns() } } catch { Issue.record("\(error)") }
        timings.write()
    }

    /// The build copy stays registered, with the hold copy next to it. When a Debug app is installed, it becomes the one
    /// registered copy instead, so it can mount.
    func keepModuleBetweenRuns() throws {
        let installed = InstallLayout(identity: DebugApp.identity).appPath
        if FileManager.default.fileExists(atPath: installed + "/" + ModuleRegistration.bundleSuffix) {
            try ModuleCopies.keepOnly(installed)
        } else {
            if let uuid = ModuleCopies.copy(of: DebugApp.appPath)?.uuid { ModuleCopies.record(uuid: uuid) }
            try ModuleCopies.engageHold()
        }
    }

    func setApproval(_ value: String) throws {
        try Data(value.utf8).write(to: approvalFile, options: .atomic)
    }

    func wipeVault() throws {
        _ = try support.isMarked()
        let ownsMount = try mountRoot.isMarked()
        if isMounted {
            guard ownsMount, unmount(mountPath, MNT_FORCE) == 0 else {
                throw HarnessError(description: "Cannot unmount the test mount at \(mountPath).")
            }
        }
        try support.remove()
        try mountRoot.remove()
        try? FileManager.default.removeItem(at: keyFile)
        try? FileManager.default.removeItem(at: secretItems)
    }

    func markVault() throws {
        try support.create()
        try mountRoot.create()
    }

    func stopDaemon() {
        let pid = DebugApp.pid
        guard pid > 0 else { return }
        timings.measure("daemon stop") {
            _ = Launchctl.run(["kill", "SIGTERM", DebugApp.service])
            _ = Harness.poll(timeout: 30) { kill(pid, 0) != 0 }
            _ = Harness.poll(timeout: 30) { !isMounted }
        }
    }

    /// Starts a new daemon through its background item. launchd starts a job at most once in 10 s (its throttle
    /// interval), also for `kickstart`, so the daemon of a job that was booted out and registered again starts at once.
    func restart() {
        bootOut()
        timings.measure("daemon start") {
            _ = DebugApp.app("--register")
            _ = Harness.poll(timeout: 15) { DebugApp.pid > 0 || DebugApp.hasExited }
        }
    }

    func bootOut() {
        stopDaemon()
        timings.measure("bootout") {
            _ = Launchctl.run(["bootout", DebugApp.service])
            _ = Harness.poll(timeout: 30) { !DebugApp.isLoaded }
        }
    }

    func register() throws {
        try timings.measure("register") {
            let registered = DebugApp.app("--register")
            guard registered.status == 0 else { throw HarnessError(description: "register failed: \(registered.stderr)") }
            guard Harness.poll(timeout: 30, { DebugApp.pid > 0 }) else { throw HarnessError(description: "launchd did not start the daemon") }
        }
    }
}

struct RegisteredDebugApp: SuiteTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        let session = Session.shared
        try session.checkPreconditions()
        do {
            try session.setUp()
        } catch {
            session.tearDown()
            throw error
        }
        do {
            try await function()
        } catch {
            session.tearDown()
            throw error
        }
        session.tearDown()
    }
}

extension Trait where Self == RegisteredDebugApp {
    static var registeredDebugApp: Self { Self() }
}

struct ReadResult: Sendable {
    var data: Data?
    var error: Int32
    var seconds: TimeInterval
}

enum PosixFile {
    static func readAll(_ path: String) -> ReadResult {
        let start = Date()
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return ReadResult(data: nil, error: errno, seconds: Date().timeIntervalSince(start)) }
        defer { close(fd) }
        return readRest(fd, start: start)
    }

    static func readRest(_ fd: Int32, start: Date = Date()) -> ReadResult {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return ReadResult(data: nil, error: errno, seconds: Date().timeIntervalSince(start))
            }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
        }
        return ReadResult(data: data, error: 0, seconds: Date().timeIntervalSince(start))
    }

    static func preadError(_ fd: Int32, at offset: off_t, count: Int = 16) -> Int32 {
        var buffer = [UInt8](repeating: 0, count: count)
        return pread(fd, &buffer, count, offset) < 0 ? errno : 0
    }

    static func openError(_ path: String, flags: Int32, mode: mode_t = 0o600) -> Int32 {
        let fd = open(path, flags | O_CLOEXEC, mode)
        if fd >= 0 {
            close(fd)
            return 0
        }
        return errno
    }

    static func statResult(_ path: String) -> (info: stat?, error: Int32, seconds: TimeInterval) {
        let start = Date()
        var info = stat()
        let result = stat(path, &info)
        return (result == 0 ? info : nil, result == 0 ? 0 : errno, Date().timeIntervalSince(start))
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}

func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func randomData(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    arc4random_buf(&bytes, count)
    return Data(bytes)
}

func quickConfig(window: Int = 5, hold: Int = 3, coolOff: Int = 3, mode: GateMode = .hold) -> Config {
    Config(gateMode: mode, windowSeconds: window, holdSeconds: hold, denyCooloffSeconds: coolOff)
}
