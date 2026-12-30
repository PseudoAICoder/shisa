import CryptoKit
import Darwin
import Foundation
import ShisaCore
import Testing

struct ProtectedFile {
    let name: String
    let link: URL
    let content: Data
    let entry: FileEntry

    var linkID: String { entry.links[0].id }
    var path: String { link.path(percentEncoded: false) }
}

enum TestItems {
    static let names = SecretItemNames(servicePrefix: DebugApp.identity.base)

    static func directory(forDeviceKeyFile keyFile: URL) -> URL {
        TestSecretItems.directory(forDeviceKeyFile: keyFile, epoch: DebugApp.epochs.current)
    }

    static func secrets(forDeviceKeyFile keyFile: URL) -> VaultSecrets {
        VaultSecrets(store: FileSecretStore(directory: directory(forDeviceKeyFile: keyFile)), names: names)
    }
}

final class TestVault {
    let session = Session.shared
    let root: URL
    let links: URL
    let started = Date()
    private let auditOffset: UInt64
    var files: [ProtectedFile] = []

    var paths: VaultPaths { session.paths }
    var keyFile: URL { session.keyFile }
    var mountPath: String { session.mountPath }

    private init() throws {
        root = session.work.appending(path: "t-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        links = root.appending(path: "links", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        let audit = Session.shared.paths.auditLog.path(percentEncoded: false)
        auditOffset = (try? FileManager.default.attributesOfItem(atPath: audit)[.size] as? UInt64) ?? 0
        try session.setApproval("approve")
        session.bootOut()
        try session.timings.measure("vault reset") {
            try session.wipeVault()
            try session.markVault()
        }
    }

    static func make(sizes: [Int], config: Config, start: Bool = true,
                     contentForSize: (Int) -> Data = randomData) throws -> TestVault {
        let vault = try TestVault()
        try vault.session.timings.measure("vault create") { try vault.create(sizes: sizes, config: config, contentForSize: contentForSize) }
        if start { vault.session.restart() }
        return vault
    }

    static func empty() throws -> TestVault {
        let vault = try TestVault()
        vault.session.restart()
        return vault
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func create(sizes: [Int], config: Config, contentForSize: (Int) -> Data) throws {
        let device = try SoftwareDeviceKey()
        let recovery = try RecoveryKey.generate()
        try device.rawRepresentation.write(to: keyFile)
        chmod(keyFile.path(percentEncoded: false), 0o600)
        let placeholder = Data("software-test-key".utf8)
        let integrityKey = try TestItems.secrets(forDeviceKeyFile: keyFile).create(deviceKey: DeviceKeyBlobs(mlkem: placeholder, p256: placeholder))
        let database = try VaultDatabase.create(
            at: paths.databaseFile, integrityKey: integrityKey,
            recipients: RecipientPublicKeys(device: device.publicKeys, recovery: recovery.publicKeys), epoch: DebugApp.epochs.current
        )
        try config.save(to: paths.configFile)
        let store = VaultStore(paths: paths, database: database)
        for size in sizes {
            let name = "cred-\(size).txt"
            let link = links.appending(path: name)
            let content = contentForSize(size)
            try content.write(to: link)
            chmod(link.path(percentEncoded: false), 0o600)
            let entry = try store.protect(link)
            files.append(ProtectedFile(name: name, link: link, content: content, entry: entry))
        }
    }

    var integrityKey: SymmetricKey {
        get throws { try TestItems.secrets(forDeviceKeyFile: keyFile).integrityKey() }
    }

    func file(size: Int) -> ProtectedFile {
        files.first { $0.content.count == size }!
    }

    func mountedPath(_ file: ProtectedFile) -> String {
        mountPath + "/" + file.linkID + "/" + file.entry.file.name
    }

    func setApproval(_ value: String) throws {
        try session.setApproval(value)
    }

    func writeConfig(_ config: Config) throws {
        try config.save(to: paths.configFile)
    }

    func audit() -> [[String: JSONValue]] {
        guard let handle = FileHandle(forReadingAtPath: paths.auditLog.path(percentEncoded: false)) else { return [] }
        defer { try? handle.close() }
        try? handle.seek(toOffset: auditOffset)
        let data = handle.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            guard let object = try? JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8)) else { return nil }
            return object
        }
    }

    func auditCount(_ event: AuditEvent) -> Int {
        audit().filter { $0["event"] == .string(event.rawValue) }.count
    }

    var daemonLog: String { DaemonLog.since(started) }

    func waitUntilServing(timeout: TimeInterval = 20) -> Bool {
        Harness.poll(timeout: timeout) {
            guard session.isMounted, currentDaemonMounted else { return false }
            var info = stat()
            return stat(mountPath + "/" + VaultVolume.neverIndexName, &info) == 0
        }
    }

    var currentDaemonMounted: Bool {
        let pid = DebugApp.pid
        guard pid > 0 else { return false }
        let lines = audit()
        guard let start = lines.lastIndex(where: { $0["event"] == .string(AuditEvent.daemonStart.rawValue) && $0["pid"] == .number(Double(pid)) }) else {
            return false
        }
        return lines[start...].contains { $0["event"] == .string(AuditEvent.volumeMount.rawValue) }
    }

    var moduleDisabled: Bool {
        audit().contains { line in
            guard line["event"] == .string(AuditEvent.mountFailed.rawValue), case .string(let reason)? = line["reason"] else { return false }
            return reason.contains("is disabled")
        }
    }

    func requireServing(sourceLocation: SourceLocation = #_sourceLocation) throws {
        try #require(!session.moduleTurnedOff, Comment(rawValue: ModuleSwitch.advice), sourceLocation: sourceLocation)
        var disabled = false
        let serving = session.timings.measure("mount") {
            Harness.poll(timeout: 20) {
                disabled = moduleDisabled
                return disabled || waitUntilServing(timeout: 0)
            }
        }
        guard !serving || disabled else { return }
        if disabled { session.recordModuleTurnedOff() }
        let failures = audit().filter { $0["event"] == .string(AuditEvent.mountFailed.rawValue) || $0["event"] == .string(AuditEvent.moduleOff.rawValue) }
        let advice = disabled ? ModuleSwitch.advice : "daemon pid \(DebugApp.pid), last exit \(DebugApp.lastExitCode ?? "-")"
        try #require(Bool(false), Comment(rawValue: "the daemon does not serve the vault: \(advice); audit: \(failures)"), sourceLocation: sourceLocation)
    }

    func plainFile(_ name: String, content: Data) throws -> URL {
        let url = links.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url)
        chmod(url.path(percentEncoded: false), 0o600)
        return url
    }

    func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))) != nil
    }

    func display(_ url: URL) -> String {
        paths.tildePath(url)
    }

    var cliEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "SHISA_TEST_DEVICE_KEY": keyFile.path(percentEncoded: false)]
    }

    func run(_ arguments: [String], stdin: Data? = nil, cli: String = DebugApp.cli, timeout: TimeInterval = 60) throws -> CommandResult {
        try Command.run(cli, arguments, environment: cliEnvironment, stdin: stdin, timeout: timeout)
    }

    struct Started {
        let process: Process
        let output: URL

        var stdout: String { (try? String(contentsOf: output, encoding: .utf8)) ?? "" }
        var pid: Int32 { process.processIdentifier }
    }

    func start(_ arguments: [String]) throws -> Started {
        let output = root.appending(path: "started-\(UUID().uuidString.prefix(6)).out")
        FileManager.default.createFile(atPath: output.path(percentEncoded: false), contents: nil)
        let process = Process()
        process.executableURL = URL(filePath: DebugApp.cli)
        process.arguments = arguments
        process.environment = cliEnvironment
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return Started(process: process, output: output)
    }

    func initialize(config: Config? = nil) throws -> String {
        let result = try session.timings.measure("init") { try run(["init"]) }
        try #require(result.status == 0, Comment(rawValue: "init failed: \(result.stderr)"))
        try session.markVault()
        if let config {
            try writeConfig(config)
            session.restart()
        }
        return try #require(Self.recoveryKey(in: result.stdout))
    }

    static func recoveryKey(in text: String) -> String? {
        text.split(whereSeparator: \.isWhitespace).map(String.init).first { $0.hasPrefix("SHRK-2-") }
    }
}
