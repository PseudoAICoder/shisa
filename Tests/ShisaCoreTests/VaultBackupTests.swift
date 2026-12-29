import Foundation
import Testing
@testable import ShisaCore

private extension VaultFixture {
    func backups() -> VaultBackups {
        VaultBackups(database: database, paths: paths, audit: AuditLog(url: paths.auditLog))
    }
}

@Suite struct VaultBackupTests {
    @Test func auditTracksBackupsAndRetentionWithoutLoggingPolls() throws {
        let vault = try VaultFixture()
        let backups = vault.backups()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let first = try backups.perform(.enable(destination: folder.path, verification: nil))
        let original = try #require(first.files.first)
        _ = try vault.store().protect(vault.target)
        _ = try backups.perform(.now)
        _ = try backups.perform(.configure(policy: .init(intervalHours: 1, retentionCount: 1)))
        let now = Date()
        backups.tick(now: now)
        backups.tick(now: now.addingTimeInterval(3601))
        _ = try backups.perform(.list)
        _ = try backups.perform(.status)
        _ = try backups.perform(.disable)
        let entries = AuditLog.entries(at: vault.paths.auditLog)
        #expect(entries.map { $0["event"] } == [
            .string("backup_saved"), .string("backup_enabled"), .string("backup_saved"),
            .string("backup_configured"), .string("backup_removed"), .string("backup_skipped"), .string("backup_disabled"),
        ])
        let configured = try #require(entries.first { $0["event"] == .string("backup_configured") })
        #expect(configured["interval_hours"] == .number(1))
        #expect(configured["retention_count"] == .number(1))
        #expect(entries.first { $0["event"] == .string("backup_removed") }?["file"] == .string(vault.paths.tildePath(URL(filePath: original))))
        #expect(entries.first { $0["event"] == .string("backup_skipped") }?["source"] == .string("scheduled"))
        #expect(entries.filter { $0["event"] == .string("backup_saved") }.last?["source"] == .string("manual"))
    }

    @Test func standaloneSnapshotsAndRestart() throws {
        let vault = try VaultFixture()
        let backups = vault.backups()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let first = try backups.perform(.enable(destination: folder.path, verification: nil))
        func read(_ file: URL) throws -> [RecoverableFile] {
            let snapshot = vault.home.url.appending(path: UUID().uuidString)
            try BackupEncryption.open(Data(contentsOf: file), recovery: vault.keys.recovery).write(to: snapshot)
            return try VaultRecoveryReader.read(at: snapshot)
        }
        let original = URL(filePath: try #require(first.files.first))
        #expect(try read(original).isEmpty)
        let resumed = vault.backups()
        let now = Date()
        resumed.tick(now: now)
        resumed.tick(now: now.addingTimeInterval(600))
        #expect(try resumed.perform(.list).files.count == 1)
        _ = try vault.store().protect(vault.target)
        resumed.tick(now: now.addingTimeInterval(601))
        resumed.tick(now: now.addingTimeInterval(900))
        #expect(try resumed.perform(.list).files.count == 1)
        resumed.tick(now: now.addingTimeInterval(86401))
        let files = try resumed.perform(.list).files
        #expect(files.count == 2)
        let latest = URL(filePath: try #require(files.first))
        #expect(try read(latest).first?.file.name == "credentials")
        #expect(try read(original).isEmpty)
        _ = try resumed.perform(.disable)
        #expect(try resumed.perform(.status).destination == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test(arguments: [false, true])
    func encryptedBackupAndMissingFolder(verifyKey: Bool) throws {
        let vault = try VaultFixture()
        _ = try vault.store().protect(vault.target)
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        let wrong = try RecoveryKey.generate()
        #expect(throws: BackupFailure.mismatch) {
            try backups.perform(.enable(destination: folder.path, verification: wrong.publicKeys))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        let report = try backups.perform(.enable(destination: folder.path, verification: verifyKey ? vault.keys.recovery.publicKeys : nil))
        let file = URL(filePath: try #require(report.files.first))
        let bytes = try Data(contentsOf: file)
        #expect(BackupEncryption.isArchive(bytes))
        #expect(bytes.range(of: Data("credentials".utf8)) == nil)
        #expect(throws: BackupEncryptionError.authenticationFailed) {
            try BackupEncryption.open(bytes, recovery: wrong)
        }
        let recovered = vault.home.url.appending(path: "restored.sqlite")
        try BackupEncryption.open(bytes, recovery: vault.keys.recovery).write(to: recovered)
        #expect(try VaultRecoveryReader.read(at: recovered).count == 1)
        try FileManager.default.moveItem(at: folder, to: vault.home.url.appending(path: "Moved"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(throws: BackupFailure.folder) { try backups.perform(.now) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(try backups.perform(.status).failure != nil)
    }

    @Test func neverBackUpIntoWatchedFolders() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Watched")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try vault.store().protectFolder(folder)
        let backups = vault.backups()
        #expect(throws: BackupFailure.watched) {
            try backups.perform(.enable(destination: folder.path, verification: nil))
        }
        #expect(try backups.perform(.status).destination == nil)
    }

    @Test func retryUsesOnlyTheOriginalDestination() throws {
        let vault = try VaultFixture()
        let backups = vault.backups()
        let folder = vault.home.url.appending(path: "Backups")
        let moved = vault.home.url.appending(path: "Offline")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try backups.perform(.enable(destination: folder.path, verification: nil))
        _ = try vault.store().protect(vault.target)
        let now = Date()
        backups.tick(now: now)
        try FileManager.default.moveItem(at: folder, to: moved)
        backups.tick(now: now.addingTimeInterval(86401))
        backups.tick(now: now.addingTimeInterval(86410))
        #expect(try backups.perform(.status).failure != nil)
        let failures = AuditLog.entries(at: vault.paths.auditLog).filter { $0["event"] == .string("backup_failed") }
        #expect(failures.count == 1)
        #expect(failures.first?["source"] == .string("scheduled"))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.moveItem(at: moved, to: folder)
        backups.tick(now: now.addingTimeInterval(86416))
        let history = try backups.perform(.list)
        #expect(history.failure == nil)
        #expect(history.files.count == 2)
        let last = AuditLog.entries(at: vault.paths.auditLog).last
        #expect(last?["event"] == .string("backup_saved"))
        #expect(last?["source"] == .string("scheduled"))
    }

    @Test func changedSettingsCannotRedirectBackups() throws {
        let vault = try VaultFixture()
        let backups = vault.backups()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try backups.perform(.enable(destination: folder.path, verification: nil))
        let url = vault.paths.supportDirectory.appending(path: "backups.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        object["mac"] = Data(repeating: 0, count: 32).base64EncodedString()
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        #expect(throws: BackupFailure.settings) { try backups.perform(.now) }
        #expect(try backups.perform(.status).failure == BackupFailure.settings.rawValue)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
        _ = try backups.perform(.enable(destination: folder.path, verification: nil, policy: .init(retentionCount: 1)))
        #expect(try backups.perform(.status).failure == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        try Data("unreadable".utf8).write(to: url)
        _ = try backups.perform(.disable)
        #expect(try backups.perform(.status) == BackupReport())
    }

    @Test func defaultPolicyAndPersistedScheduleSkipIdenticalVersions() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        let initial = try backups.perform(.enable(destination: folder.path, verification: nil))
        #expect(initial.policy.intervalHours == 24)
        #expect(initial.policy.retentionCount == 14)
        #expect(try backups.perform(.now).skipped)
        let next = Date().addingTimeInterval(86401)
        backups.tick(now: next)
        let resumed = vault.backups()
        _ = try vault.store().protect(vault.target)
        resumed.tick(now: next.addingTimeInterval(86399))
        #expect(try resumed.perform(.list).files == initial.files)
        resumed.tick(now: next.addingTimeInterval(86400))
        #expect(try resumed.perform(.list).files.count == 2)
        _ = try resumed.perform(.disable)
        #expect(try resumed.perform(.enable(destination: folder.path, verification: nil)).skipped)
    }

    @Test func policyBoundsAndOneHourChecks() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        for (hours, keep) in [(0, 1), (49, 30), (24, 0), (1, 31)] {
            let policy = BackupPolicy(intervalHours: hours, retentionCount: keep)
            #expect(throws: BackupFailure.policy) {
                try backups.perform(.enable(destination: folder.path, verification: nil, policy: policy))
            }
            #expect(throws: BackupFailure.policy) { try backups.perform(.configure(policy: policy)) }
        }
        _ = try backups.perform(.enable(destination: folder.path, verification: nil, policy: .init(intervalHours: 48, retentionCount: 30)))
        _ = try backups.perform(.configure(policy: .init(intervalHours: 1, retentionCount: 2)))
        let now = Date()
        _ = try vault.store().protect(vault.target)
        let resumed = vault.backups()
        resumed.tick(now: now.addingTimeInterval(3500))
        #expect(try resumed.perform(.list).files.count == 1)
        resumed.tick(now: now.addingTimeInterval(3600))
        #expect(try resumed.perform(.list).files.count == 2)
        #expect(try resumed.perform(.status).policy == BackupPolicy(intervalHours: 1, retentionCount: 2))
    }

    @Test func rotationOnlyRemovesOwnedCopiesAndReplacesMissingBackups() throws {
        let vault = try VaultFixture()
        let other = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        let second = other.backups()
        let unrelated = try second.perform(.enable(destination: folder.path, verification: nil))
        let first = try backups.perform(.enable(destination: folder.path, verification: nil, policy: .init(retentionCount: 2)))
        let path = try #require(first.files.first)
        #expect(path.contains(vault.database.recipients.recovery.backupIdentifier))
        #expect(try backups.perform(.list).files == [path])
        _ = try vault.store().protect(vault.target)
        let next = try backups.perform(.now)
        #expect(try backups.perform(.list).files.count == 2)
        _ = try vault.database.setUnlockTogether(true, group: "example")
        let latest = try backups.perform(.now)
        #expect(try backups.perform(.list).files == latest.files + next.files)
        #expect(!FileManager.default.fileExists(atPath: path))
        _ = try backups.perform(.configure(policy: .init(retentionCount: 1)))
        #expect(try backups.perform(.list).files == latest.files)
        #expect(try second.perform(.list).files == unrelated.files)
        try FileManager.default.removeItem(atPath: #require(latest.files.first))
        let replacement = try backups.perform(.now)
        #expect(!replacement.skipped)
        #expect(replacement.files != latest.files)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func fifteenthCopyRetiresOnlyTheOldestManagedBackup() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let legacy = folder.appending(path: "Shisa 2026-01-01 00-00-00.000 UTC \(UUID().uuidString).shisabackup")
        try Data("earlier backup".utf8).write(to: legacy)
        let backups = vault.backups()
        let first = try backups.perform(.enable(destination: folder.path, verification: nil))
        var expected = [String]()
        for index in 1...14 {
            _ = try vault.database.setUnlockTogether(true, group: "group-\(index)")
            let saved = try backups.perform(.now)
            #expect(!saved.skipped)
            expected.insert(try #require(saved.files.first), at: 0)
        }
        #expect(try backups.perform(.list).files == expected)
        let oldest = try #require(first.files.first)
        #expect(!FileManager.default.fileExists(atPath: oldest))
        #expect(try Data(contentsOf: legacy) == Data("earlier backup".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 15)
    }

    @Test func rotationPreservesAReplacementAtAnOldBackupPath() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        let first = try backups.perform(.enable(destination: folder.path, verification: nil, policy: .init(retentionCount: 1)))
        let path = URL(filePath: try #require(first.files.first))
        let userFile = Data("user file".utf8)
        try userFile.write(to: path, options: .atomic)
        let replacement = try backups.perform(.now)
        #expect(!replacement.skipped)
        #expect(try Data(contentsOf: path) == userFile)
        #expect(try backups.perform(.list).files == replacement.files)
    }

    @Test func interruptedPublicationIsReconciledBeforeSavingAgain() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        _ = try backups.perform(.enable(destination: folder.path, verification: nil))
        let settings = vault.paths.supportDirectory.appending(path: "backups.json")
        let pending = vault.paths.supportDirectory.appending(path: "backups.pending")
        let initial = try Data(contentsOf: settings)
        _ = try vault.store().protect(vault.target)
        let saved = try backups.perform(.now)
        try FileManager.default.moveItem(at: settings, to: pending)
        try initial.write(to: settings)
        let resumed = vault.backups()
        let result = try resumed.perform(.now)
        #expect(result.skipped)
        #expect(result.files == saved.files)
        #expect(!FileManager.default.fileExists(atPath: pending.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        try FileManager.default.moveItem(at: settings, to: pending)
        try initial.write(to: settings)
        try FileManager.default.removeItem(atPath: #require(saved.files.first))
        #expect(try !resumed.perform(.now).skipped)
        #expect(try resumed.perform(.list).files.count == 2)
    }

    @Test func replacedMiddleCopyDoesNotDisplaceAnIntactBackup() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        let first = try backups.perform(.enable(destination: folder.path, verification: nil))
        _ = try vault.store().protect(vault.target)
        let middle = try backups.perform(.now)
        _ = try vault.database.setUnlockTogether(true, group: "other")
        let latest = try backups.perform(.now)
        let replaced = URL(filePath: try #require(middle.files.first))
        try Data("replacement".utf8).write(to: replaced)
        _ = try backups.perform(.configure(policy: .init(retentionCount: 2)))
        #expect(try backups.perform(.list).files == latest.files + first.files)
        #expect(try Data(contentsOf: replaced) == Data("replacement".utf8))
    }

    @Test func approvedPolicySurvivesFailedCleanupAndNextScheduledSave() throws {
        let vault = try VaultFixture()
        let folder = vault.home.url.appending(path: "Backups")
        let moved = vault.home.url.appending(path: "Offline")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = vault.backups()
        _ = try backups.perform(.enable(destination: folder.path, verification: nil))
        _ = try vault.store().protect(vault.target)
        _ = try backups.perform(.now)
        try FileManager.default.moveItem(at: folder, to: moved)
        let policy = BackupPolicy(intervalHours: 1, retentionCount: 1)
        let changed = try backups.perform(.configure(policy: policy))
        #expect(changed.failure != nil)
        let resumed = vault.backups()
        #expect(try resumed.perform(.status).policy == policy)
        #expect(try FileManager.default.contentsOfDirectory(atPath: moved.path).count == 2)
        try FileManager.default.moveItem(at: moved, to: folder)
        _ = try vault.database.setUnlockTogether(true, group: "after")
        resumed.tick(now: Date().addingTimeInterval(3601))
        #expect(try resumed.perform(.list).files.count == 1)
        #expect(try resumed.perform(.now).skipped)
    }
}
