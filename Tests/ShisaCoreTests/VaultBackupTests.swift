import Foundation
import Testing
@testable import ShisaCore

@Suite struct VaultBackupTests {
    @Test func standaloneSnapshotsAndRestart() throws {
        let vault = try VaultFixture()
        let backups = VaultBackups(database: vault.database, paths: vault.paths)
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
        let resumed = VaultBackups(database: vault.database, paths: vault.paths)
        let now = Date()
        resumed.tick(now: now)
        resumed.tick(now: now.addingTimeInterval(600))
        #expect(try resumed.perform(.list).files.count == 1)
        _ = try vault.store().protect(vault.target)
        resumed.tick(now: now.addingTimeInterval(601))
        resumed.tick(now: now.addingTimeInterval(900))
        #expect(try resumed.perform(.list).files.count == 1)
        resumed.tick(now: now.addingTimeInterval(901))
        let files = try resumed.perform(.list).files
        #expect(files.count == 2)
        let latest = URL(filePath: try #require(files.first))
        #expect(try read(latest).first?.file.name == "credentials")
        #expect(try read(original).isEmpty)
        _ = try resumed.perform(.disable)
        #expect(try resumed.perform(.status).destination == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func encryptedBackupAndMissingFolder() throws {
        let vault = try VaultFixture()
        _ = try vault.store().protect(vault.target)
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let backups = VaultBackups(database: vault.database, paths: vault.paths)
        let wrong = try RecoveryKey.generate()
        #expect(throws: BackupFailure.mismatch) {
            try backups.perform(.enable(destination: folder.path, verification: wrong.publicKeys))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        let report = try backups.perform(.enable(destination: folder.path, verification: vault.keys.recovery.publicKeys))
        let file = URL(filePath: try #require(report.files.first))
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data("credentials".utf8)) == nil)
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
        let backups = VaultBackups(database: vault.database, paths: vault.paths)
        #expect(throws: BackupFailure.watched) {
            try backups.perform(.enable(destination: folder.path, verification: nil))
        }
        #expect(try backups.perform(.status).destination == nil)
    }

    @Test func retryUsesOnlyTheOriginalDestination() throws {
        let vault = try VaultFixture()
        let backups = VaultBackups(database: vault.database, paths: vault.paths)
        let folder = vault.home.url.appending(path: "Backups")
        let moved = vault.home.url.appending(path: "Offline")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try backups.perform(.enable(destination: folder.path, verification: nil))
        _ = try vault.store().protect(vault.target)
        let now = Date()
        backups.tick(now: now)
        try FileManager.default.moveItem(at: folder, to: moved)
        backups.tick(now: now.addingTimeInterval(300))
        #expect(try backups.perform(.status).failure != nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.moveItem(at: moved, to: folder)
        backups.tick(now: now.addingTimeInterval(315))
        let history = try backups.perform(.list)
        #expect(history.failure == nil)
        #expect(history.files.count == 2)
    }

    @Test func changedSettingsCannotRedirectBackups() throws {
        let vault = try VaultFixture()
        let backups = VaultBackups(database: vault.database, paths: vault.paths)
        let folder = vault.home.url.appending(path: "Backups")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try backups.perform(.enable(destination: folder.path, verification: nil))
        let url = vault.paths.supportDirectory.appending(path: "backups.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        object["mac"] = Data(repeating: 0, count: 32).base64EncodedString()
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        #expect(throws: BackupFailure.settings) { try backups.perform(.now) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
    }

    @Test func continuousChangesHaveDeadline() {
        var schedule = BackupSchedule()
        let now = Date()
        for minute in 0...60 {
            let due = schedule.due(Data([UInt8(minute)]), saved: Data(), now: now.addingTimeInterval(Double(minute * 60)))
            #expect(due == (minute == 60))
        }
    }
}
