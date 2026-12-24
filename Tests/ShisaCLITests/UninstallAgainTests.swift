import Darwin
import Foundation
import ShisaControl
import ShisaTestSupport
import Testing
@testable import ShisaCore
@testable import ShisaClient

private final class StoreDaemon: ControlClient, CommandRunner, @unchecked Sendable {
    let home: TempHome
    let layout: InstallLayout
    let factory = SoftwareKeyFactory()
    private(set) var store: VaultStore?
    private(set) var prompts = 0
    private var plain: [String: Data] = [:]
    private var reply: ControlResponse = .ok
    var beforeStop: () throws -> Void = {}
    var whileListing: () throws -> Void = {}
    var refusesUnprotect = false

    var paths: VaultPaths { VaultPaths(home: home.url, identity: layout.identity) }

    init(layout: InstallLayout = InstallLayout()) throws {
        home = try TempHome()
        self.layout = layout
        _ = try VaultInitializer(paths: paths, factory: factory).create()
        try start()
    }

    func start() throws { store = VaultStore(paths: paths, database: try factory.openDatabase(paths)) }

    func stop() {
        store?.database.close()
        store = nil
    }

    func protect(_ name: String) throws -> URL {
        let url = home.url.appending(path: name)
        let content = randomBytes(100)
        try content.write(to: url)
        let entry = try #require(store).protect(url)
        plain[entry.file.id] = content
        return url
    }

    func isPlain(_ url: URL) throws -> Bool {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.type] as? FileAttributeType == .typeRegular
    }

    func send(_ request: ControlRequest) throws {
        let database = try #require(store).database
        switch request {
        case .list:
            let catalog = try database.catalog()
            try whileListing()
            reply = .list(catalog.files.map { ListItem(entry: FileEntry(file: $0, links: catalog.links(of: $0.id)), readableUntil: nil, versions: []) },
                          folders: catalog.folders, groups: [])
        case .unprotect:
            prompts += 1
            guard !refusesUnprotect else {
                reply = .error(code: .denied, message: "approval denied")
                return
            }
            let catalog = try database.catalog()
            var entries: [FileEntry] = []
            for file in catalog.files where file.state == .active {
                let link = try #require(catalog.links(of: file.id).first)
                try FileIO.atomicWrite(try #require(plain[file.id]), to: paths.expand(link.path))
                entries.append(FileEntry(file: try database.markDeleted(fileID: file.id, removingLink: link.id), links: [link]))
            }
            reply = .unprotected(entries)
        default: reply = .ok
        }
    }

    func receive(timeout: TimeInterval?) throws -> ControlResponse {
        if case .error(let code, let message, let check) = reply { throw ClientError(code: code, message: message, check: check) }
        return reply
    }

    func subscribe(after: Int?) throws -> any EventStream { throw ClientError.daemonNotRunning }
    func close() {}

    func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        switch arguments.first {
        case "--unregister":
            do { try beforeStop() } catch { Issue.record(error) }
            stop()
            return CommandResult(status: 0, output: "")
        case "print": return CommandResult(status: store == nil ? 113 : 0, output: "")
        default: return CommandResult(status: 0, output: "")
        }
    }

    @discardableResult
    func uninstall() throws -> [String] {
        var lines: [String] = []
        let item = BackgroundItem(layout: layout, app: layout.appPath, uid: getuid(), runner: self)
        try Uninstaller(paths: paths, item: item, mountedPaths: { [] }, connect: { [self] in
            guard store != nil else { throw ClientError.daemonNotRunning }
            return self
        }, skillEnvironment: [:], out: { lines.append($0) }).run()
        return lines
    }

    var nothingNeedsTheApp: Bool { VaultClient(paths: paths) { throw ClientError.daemonNotRunning }.nothingNeedsTheApp() }
}

@Suite struct UninstallAgainTests {
    @Test func aSecondUninstallGoesOnWithoutTheDaemon() throws {
        let daemon = try StoreDaemon()
        let file = try daemon.protect("key")
        #expect(!daemon.nothingNeedsTheApp)
        #expect(try daemon.uninstall().contains("Unprotected ~/key"))
        #expect(try daemon.isPlain(file))
        #expect(daemon.nothingNeedsTheApp)
        let again = try daemon.uninstall()
        #expect(again.first?.hasPrefix("An earlier uninstall made the protected files normal files again.") == true)
        #expect(daemon.prompts == 1)
    }

    @Test func aStoppedDaemonIsNoProof() throws {
        let daemon = try StoreDaemon()
        _ = try daemon.protect("key")
        daemon.stop()
        #expect(throws: ClientError.daemonNotRunning) { try daemon.uninstall() }
        #expect(!daemon.nothingNeedsTheApp)
    }

    @Test func aRefusedUninstallLeavesNoRecord() throws {
        let daemon = try StoreDaemon()
        _ = try daemon.protect("key")
        daemon.refusesUnprotect = true
        #expect(throws: ClientError.denied("approval denied")) { try daemon.uninstall() }
        #expect(daemon.store != nil, "the daemon still runs")
        daemon.stop()
        #expect(throws: ClientError.daemonNotRunning) { try daemon.uninstall() }
    }

    @Test func aFileThatIsProtectedLaterMakesTheRecordInvalid() throws {
        let daemon = try StoreDaemon()
        _ = try daemon.protect("key")
        try daemon.uninstall()
        try daemon.start()
        #expect(daemon.nothingNeedsTheApp, "a daemon that changed nothing protects nothing")
        let later = try daemon.protect("later")
        daemon.stop()
        #expect(!daemon.nothingNeedsTheApp)
        #expect(throws: ClientError.daemonNotRunning) { try daemon.uninstall() }
        try daemon.start()
        try daemon.uninstall()
        #expect(try daemon.isPlain(later))
        #expect(daemon.nothingNeedsTheApp)
    }

    @Test func aFileThatIsProtectedWhileTheDaemonStopsEndsTheUninstall() throws {
        let daemon = try StoreDaemon()
        _ = try daemon.protect("key")
        daemon.beforeStop = { _ = try daemon.protect("late") }
        let error = #expect(throws: ClientError.self) { try daemon.uninstall() }
        #expect(error?.kind == .failure)
        #expect(error?.message.contains("--register") == true)
        #expect(throws: ClientError.daemonNotRunning) { try daemon.uninstall() }
    }

    @Test func aFileThatIsProtectedDuringTheLastAnswerIsFound() throws {
        let daemon = try StoreDaemon()
        _ = try daemon.protect("key")
        var answers = 0
        daemon.whileListing = {
            answers += 1
            if answers == 2 { _ = try daemon.protect("late") }
        }
        #expect(throws: ClientError.self) { try daemon.uninstall() }
        #expect(daemon.store != nil, "the daemon still runs, so the user can uninstall again")
        daemon.whileListing = {}
        try daemon.uninstall()
        #expect(daemon.nothingNeedsTheApp)
    }

    @Test func changesInTheWriteAheadLogAreNoProof() throws {
        let daemon = try StoreDaemon()
        try daemon.uninstall()
        #expect(daemon.nothingNeedsTheApp)
        try Data("x".utf8).write(to: URL(filePath: daemon.home.paths.databaseFile.path(percentEncoded: false) + "-wal"))
        #expect(!daemon.nothingNeedsTheApp)
    }

    @Test(arguments: [BuildFlavor.debug, .release])
    func contributorUninstallKeepsTheVault(flavor: BuildFlavor) throws {
        let identity = BuildIdentity(flavor: flavor, team: "TEST123456", baseBundle: "com.example.shisa")
        let layout = InstallLayout(identity: identity)
        let daemon = try StoreDaemon(layout: layout)
        let file = try daemon.protect("key")
        let paths = daemon.paths
        let appFolder = URL(filePath: layout.userFolder(home: paths.home.path(percentEncoded: false)), directoryHint: .isDirectory)
        #expect(appFolder.standardizedFileURL == paths.supportDirectory.standardizedFileURL)
        let stateFiles = ["app.lock", "pending-manifest.json", "last-accepted-manifest.json"]
            .map { appFolder.appending(path: $0) }
        let recoveryCopy = paths.supportDirectory.appending(path: SecurityEpochs.storeCopyName(fromEpoch: 1))
        let config = try Data(contentsOf: paths.configFile)
        daemon.stop()
        try FileManager.default.copyItem(at: paths.databaseFile, to: recoveryCopy)
        try daemon.start()
        let recovery = try Data(contentsOf: recoveryCopy)
        for state in stateFiles { try Data("app state".utf8).write(to: state) }

        try daemon.uninstall()

        #expect(try daemon.isPlain(file))
        #expect(try Data(contentsOf: paths.configFile) == config)
        #expect(try Data(contentsOf: recoveryCopy) == recovery)
        #expect(daemon.nothingNeedsTheApp)
        #expect(stateFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) })
        try daemon.start()
        #expect(daemon.store != nil)
    }

    @Test func theRecordStaysWhenTheFolderOfTheAppGoes() throws {
        let daemon = try StoreDaemon(layout: InstallLayout(identity: .officialFixture(.debug)))
        let folder = daemon.layout.userFolder(home: daemon.home.url.path(percentEncoded: false))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try daemon.uninstall()
        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(daemon.nothingNeedsTheApp)
        #expect(try mode(RestoredRecord.file(daemon.paths)) == 0o600)
    }
}
