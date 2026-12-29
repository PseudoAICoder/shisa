import ArgumentParser
import Foundation
import ShisaCore
import ShisaTestSupport
import Synchronization
import Testing
@testable import ShisaClient
@testable import shisa

/// The Mac app has no function that the CLI does not have (contract rule R3).
@Suite struct AppActionTests {
    static let values: [CLICommand.Place: [String]] = [
        .path: ["~/.netrc"], .folder: ["~/.aws"], .file: ["~/Downloads/new"], .group: ["aws"], .time: ["10m"], .result: ["refused"], .id: ["3f9a0c1d2e4b5a67"],
    ]

    @Test(arguments: AppAction.allCases)
    func eachCommandIsInTheCLIWithItsOptions(_ action: AppAction) throws {
        guard let command = action.command else { return }
        let entry = try #require(CLIReference.tree(Shisa.configuration.subcommands, prefix: []).first { $0.path == command.path },
                                 "\(action.rawValue): shisa \(command.path.joined(separator: " ")) is not a command")
        let words = try #require(command.words(Self.values))
        let parsed = try Shisa.parseAsRoot(words)
        #expect(ObjectIdentifier(type(of: parsed)) == ObjectIdentifier(entry.command), "\(command.usage)")
        let required = try #require(command.words(Self.values.filter { place, _ in command.needs(place) }))
        #expect(throws: Never.self, "\(command.usage) without its optional values") { _ = try Shisa.parseAsRoot(required) }
    }

    @Test func actionsWithoutASingleCLICommand() {
        let none = AppAction.allCases.filter { $0.command == nil }
        #expect(Set(none) == [.openWindow, .finishSetup, .checkForUpdates, .quit, .openSettingsPane, .showAbout, .allowBackgroundItems,
                              .turnOnFileSystem, .allowNotifications, .revealInFinder, .copyCLICommand, .editGroups, .chooseMenuBarIcon])
    }

    @Test func theUsageIsThatOfTheAppSpec() {
        #expect(AppAction.approveFile.command?.usage == "shisa approve PATH --for TIME")
        #expect(AppAction.protectFile.command?.usage == "shisa protect PATH [--group GROUP]")
        #expect(AppAction.showActivity.command?.usage == "shisa log [--file PATH] [--result RESULT]")
        #expect(AppAction.createVaultAgain.command?.usage == "shisa init --replace-keys")
    }

    @Test func theCopiedCommandIsSafeForAShell() {
        let update = AppAction.replaceContent.command
        let release = InstallLayout(identity: .officialFixture(.release))
        #expect(update?.line([.path: ["~/my keys/a"], .file: ["/tmp/new"]], layout: release) == "shisa update ~/'my keys/a' --from /tmp/new")
        #expect(update?.line([.path: ["~/a"]], layout: release) == nil, "a place with no value gives no command")
        #expect(AppAction.deleteFile.command?.line([.id: ["~/a\nb"]], layout: release) == nil)
        #expect(AppAction.lockNow.command?.line([:], layout: InstallLayout(identity: .officialFixture(.debug))) == "shisa-debug lock")
        #expect(AppAction.addToGroup.command?.line([.group: ["my group"], .path: ["~/a", "~/b"]], layout: release)
            == "shisa groups add 'my group' ~/a ~/b")
    }

    @Test func commandsUseTheSameGroupWhenItsNameStartsWithAHyphen() throws {
        let group = "-- 中文,测试 '"
        let layout = InstallLayout(identity: .officialFixture(.release))
        let values: [CLICommand.Place: [String]] = [.group: [group]]
        let set = try #require(AppAction.unlockGroupTogether.command)
        let setWords = try #require(set.words(values))
        let mark = try #require(Shisa.parseAsRoot(setWords) as? GroupSetCommand)
        #expect(mark.group == group && mark.unlockTogether)
        #expect(set.line(values, layout: layout) == #"shisa groups set --unlock-together -- '-- 中文,测试 '\'''"#)

        let approve = try #require(AppAction.approveGroup.command)
        let approveWords = try #require(approve.words(values))
        let approval = try #require(Shisa.parseAsRoot(approveWords) as? ApproveCommand)
        #expect(approval.group == [group])
        #expect(approve.line(values, layout: layout) == #"shisa approve --group='-- 中文,测试 '\'''"#)
    }
}

extension CLICommand {
    func needs(_ place: Place) -> Bool {
        arguments.contains { argument in
            switch argument {
            case .value(place), .option(_, place): true
            default: false
            }
        }
    }
}

private final class RequestTrace: ControlClient {
    let sent = Mutex<[ControlRequest]>([])
    let item: ListItem

    init(id: String) {
        let now = Date()
        let file = VaultFile(id: id, name: "old", size: 1, mode: 0o600, added: now, state: .deleted, deletedAt: now)
        let version = VaultVersion(id: "cc11dd22ee33ff44", fileID: id, size: 1, stored: now, replaced: now, cause: .update)
        item = ListItem(entry: FileEntry(file: file, links: []), readableUntil: nil, versions: [version])
    }

    func send(_ request: ControlRequest) { sent.withLock { $0.append(request) } }

    func receive(timeout: TimeInterval?) throws -> ControlResponse {
        if sent.withLock({ $0.last }) == .list { return .list([item], folders: [], groups: []) }
        throw ClientError.denied("Recorded")
    }

    func subscribe(after: Int?) throws -> any EventStream { throw ClientError.failure("unexpected subscription") }
    func close() {}
}

extension AppActionTests {
    @Test func copiedCommandsSendTheSameVaultRequests() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = VaultPaths(home: root)
        let id = "3f9a0c1d2e4b5a67"
        let file = paths.expand("~/.netrc")
        let source = paths.expand("~/Downloads/new")
        try FileManager.default.createDirectory(at: paths.expand("~/.aws"), withIntermediateDirectories: true)
        let folder = ClientPaths.absolute("~/.aws", paths: paths)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: file)
        try Data("two".utf8).write(to: source)
        let path = file.path(percentEncoded: false)
        let dir = folder.path(percentEncoded: false)
        let cases: [(AppAction, [ControlRequest])] = [
            (.showState, [.status]), (.showGrants, [.status]), (.showFiles, [.list]), (.showGroups, [.groupList]),
            (.lockNow, [.lock]), (.createVault, [.initialize(replaceKeys: false)]), (.createVaultAgain, [.initialize(replaceKeys: true)]),
            (.protectFile, [.list, .protect(path: path, groups: ["aws"], content: Data("one".utf8))]),
            (.protectFolder, [.protectFolder(path: dir, groups: ["aws"])]),
            (.approveFile, [.approve(selection: VaultClient.selection([file]), seconds: 600)]),
            (.replaceContent, [.update(path: path, content: Data("two".utf8))]),
            (.addToGroup, [.groupAdd(group: "aws", paths: [path])]), (.removeFromGroup, [.groupRemove(group: "aws", paths: [path])]),
            (.unprotectFile, [.list, .unprotect(selection: VaultClient.selection([file]))]),
            (.unprotectFolder, [.list, .unprotect(selection: VaultClient.selection([], folders: [folder]))]),
            (.deleteFile, [.delete(.id(id))]), (.restoreFile, [.undelete(.id(id))]),
            (.purgeFile, [.list, .purge(fileIDs: [id], allDeleted: false)]), (.purgeOldVersions, [.list, .purgeVersions(fileIDs: [id])]),
            (.deleteGroup, [.groupDelete(group: "aws")]), (.unlockGroupTogether, [.groupSet(group: "aws", unlockTogether: true)]),
            (.unlockGroupSeparately, [.groupSet(group: "aws", unlockTogether: false)]),
            (.approveGroup, [.approve(selection: VaultClient.selection(groups: ["aws"]), seconds: 600)]),
        ]
        let local: Set<AppAction> = [.runChecks, .checkAgain, .showActivity, .uninstall]
        #expect(Set(cases.map(\.0)) == Set(AppAction.allCases.filter { $0.command != nil }).subtracting(local))
        for (action, expected) in cases {
            var words = try #require(action.command?.words(Self.values))
            if action == .purgeFile || action == .purgeOldVersions { words.append("--yes") }
            let command = try Shisa.parseAsRoot(words)
            let trace = RequestTrace(id: id)
            let client = VaultClient(paths: paths, connect: { trace })
            do {
                if let setup = command as? InitCommand {
                    try setup.initialize(using: client)
                } else {
                    let vault = try #require(command as? any VaultCommand)
                    try vault.run(using: client)
                }
            } catch ClientError.denied("Recorded") {}
            #expect(trace.sent.withLock { $0 } == expected, "\(action.rawValue)")
        }
    }

    @Test func reloadIsACLIRequest() throws {
        let command = try #require(try Shisa.parseAsRoot(["reload"]) as? ReloadCommand)
        let trace = RequestTrace(id: "3f9a0c1d2e4b5a67")
        #expect(throws: ClientError.denied("Recorded")) { try command.run(using: VaultClient(connect: { trace })) }
        #expect(trace.sent.withLock { $0 } == [.reload])
    }
}
