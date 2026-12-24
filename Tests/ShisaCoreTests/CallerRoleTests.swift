import Foundation
import Testing
@testable import ShisaCore

@Suite struct CallerRoleTests {
    static let appRequests: Set<ControlOperation> = [
        .status, .list, .groupList, .subscribe, .shown, .lock, .initialize, .protect, .protectFolder, .update, .unprotect, .delete,
        .undelete, .purge, .purgeVersions, .approve, .groupAdd, .groupRemove, .groupDelete, .groupSet,
    ]

    @Test(arguments: ControlOperation.allCases) func theTableSaysWhatEachRoleMaySend(_ operation: ControlOperation) {
        #expect(CallerRole.cli.allows(operation) == (operation != .shown))
        #expect(CallerRole.app.allows(operation) == Self.appRequests.contains(operation))
        #expect(!CallerRole.fileSystem.allows(operation))
    }

    @Test func theAppNeverLeasesOrReloads() {
        #expect(!CallerRole.app.allows(.lease) && !CallerRole.app.allows(.reload))
    }

    @Test func eachRequestHasTheOperationOfItsWireName() throws {
        for request in ControlProtocolTests.requests {
            let object = try #require(JSONSerialization.jsonObject(with: ControlCoding.encode(request)) as? [String: Any])
            #expect(object["op"] as? String == request.operation.rawValue)
        }
        #expect(Set(ControlProtocolTests.requests.map(\.operation)) == Set(ControlOperation.allCases))
    }

    @Test func namesFindOnlyTheRolesOfTheBuild() {
        #expect(CallerRole.fixed.map(\.description) == ["cli", "app", "file_system"])
        for role in CallerRole.fixed { #expect(CallerRole(name: role.description) == role) }
        #expect(CallerRole(name: "approver:1") == nil && CallerRole(name: "") == nil)
    }

    @Test func todaysProgramsSpeakOneVersionWithTodaysLimits() {
        for role in CallerRole.fixed {
            #expect(role.rules.versions == 6...6)
            #expect(role.rules.limits == RoleLimits(maxMessageBytes: 4 << 20, idleTimeout: 10, maxConnections: 32))
        }
    }

    @Test func theVersionErrorNamesTheRange() {
        #expect(ProtocolVersionText.unsupported(7, supported: 6...6) == "unsupported protocol version 7; the daemon supports version 6")
        #expect(ProtocolVersionText.unsupported(nil, supported: 6...7)
            == "unsupported protocol version (none given); the daemon supports versions 6 to 7")
    }

    @Test func anAuditLineOfARequestNamesTheRole() throws {
        let home = try TempHome()
        let audit = AuditLog(url: home.paths.auditLog)
        AuditCaller.$role.withValue(.app) { _ = audit.record(.lock) }
        audit.record(.daemonStart)
        let lines = AuditLog.entries(at: audit.url)
        #expect(lines.map { $0["role"] } == [.string("app"), nil])
    }
}

@Suite struct VaultStatusTests {
    @Test func eachClosedStateReportsItsCauseWithoutLocalEvidence() throws {
        let check = RuntimeCheck(id: .installLocation, outcome: .doNotMount, detail: "not in /Applications", fix: "Install it")
        let cases: [(VaultStatus, VaultStatus.State, ControlErrorCode, String)] = [
            (.none, .none, .notFound, "No vault exists. Run `shisa init`."),
            (.closed(check), .closed, .failure, "The installation location or its permissions are incorrect."),
            (.locked, .locked, .failure, "The secret store is locked. Unlock the device and try again."),
            (.starting, .starting, .failure, "The daemon is starting. Try again."),
        ]
        for (status, state, code, message) in cases {
            #expect(status.state == state)
            #expect(status.refusal?.code == code && status.refusal?.message == message)
            let report = StatusReport(closed: status)
            let encoded = try ControlCoding.encode(report)
            let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(Set(object.keys) == ["vault", "checks", "hold_reasons"])
            #expect(object["vault"] as? [String: String] == ["state": state.rawValue])
            #expect(!String(decoding: encoded, as: UTF8.self).contains("/Applications"))
            #expect(try ControlCoding.decode(StatusReport.self, from: encoded) == report)
            #expect(ControlResponse.status(report).refusal?.message == message)
        }
        #expect(VaultStatus.open.refusal == nil)
        #expect(VaultStatus.closed(check).check == CheckID.installLocation.result(.fail))
    }

    @Test func aVaultEpochAndABuildEpochHaveDifferentCheckKeys() {
        let vault = RuntimeChecks.storeEpoch(bundle: 1, store: 2)
        let build = RuntimeChecks.bundleEpoch(1, built: 2, placement: .noBundle(executable: "x"), layout: InstallLayout())
        let secrets = RuntimeChecks.secrets(failure: "x")
        #expect(vault.result.reference == CheckReference(group: .vault, id: "vault_epoch"))
        #expect(build.result.reference == CheckReference(group: .platform, id: "security_epoch"))
        #expect(secrets.result.reference == CheckReference(group: .vault, id: "integrity"))
        let report = StatusReport(closed: .closed(secrets), checks: [vault.result, build.result, secrets.result])
        #expect(report.checks == [secrets.result, vault.result, build.result])
    }
}

@Suite struct EmptyVaultTests {
    @Test func aNewVaultHasNoEntryAndAProtectedOrDeletedFileIsOne() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        #expect(try vault.database.hasNoEntry())
        let url = home.url.appending(path: "key")
        try writeFile(randomContent(20), at: url)
        let entry = try vault.store.protect(url)
        #expect(try !vault.database.hasNoEntry())
        _ = try vault.store.delete(fileID: entry.file.id)
        #expect(try !vault.database.hasNoEntry())
        _ = try vault.store.purge(fileID: entry.file.id)
        #expect(try vault.database.hasNoEntry())
    }

    @Test func aWatchedFolderIsAnEntry() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        let folder = home.url.appending(path: "watched", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try vault.store.protectFolder(folder, groups: [])
        #expect(try !vault.database.hasNoEntry())
    }

    @Test func aRowThatFailsItsMACStillCounts() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        let url = home.url.appending(path: "key")
        try writeFile(randomContent(20), at: url)
        _ = try vault.store.protect(url)
        try vault.database.connection.run("UPDATE files SET size = size + 1")
        #expect(try vault.database.catalog().files.isEmpty)
        #expect(try !vault.database.hasNoEntry())
    }

    @Test func aClosedStoreRefusesEachUse() throws {
        let home = try TempHome()
        let vault = try TestVault(paths: home.paths)
        #expect(!vault.database.isClosed)
        vault.database.close()
        vault.database.close()
        #expect(vault.database.isClosed)
        #expect(throws: VaultDatabaseError.database(SQLiteConnection.closedError)) { try vault.database.catalog() }
        let url = home.url.appending(path: "key")
        let content = randomContent(20)
        try writeFile(content, at: url)
        #expect(throws: (any Error).self) { try vault.store.protect(url) }
        #expect(try Data(contentsOf: url) == content)
    }
}
