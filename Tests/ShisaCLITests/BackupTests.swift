import ArgumentParser
import Foundation
import ShisaClient
import Testing
@testable import ShisaCore
@testable import shisa

@Suite struct BackupCLITests {
    @Test(arguments: [false, true])
    func enableAcceptsADestinationAndOptionalVerification(_ verify: Bool) throws {
        let arguments = ["backup", "enable", "--destination", "backups"]
        let command = try #require(Shisa.parseAsRoot(arguments + (verify ? ["--verify-key"] : [])) as? BackupEnableCommand)
        #expect(command.destination == "backups")
        #expect(command.verifyKey == verify)
        #expect(command.policy == BackupPolicy(intervalHours: 24, retentionCount: 14))
    }

    @Test func enableAcceptsACustomPolicy() throws {
        let command = try #require(Shisa.parseAsRoot([
            "backup", "enable", "--destination", "backups", "--interval-hours", "12", "--keep", "30",
        ]) as? BackupEnableCommand)
        #expect(command.policy == BackupPolicy(intervalHours: 12, retentionCount: 30))
    }

    @Test func configureAcceptsAPolicyWithoutADestination() throws {
        let command = try #require(Shisa.parseAsRoot([
            "backup", "configure", "--interval-hours", "6", "--keep", "20",
        ]) as? BackupConfigureCommand)
        #expect(command.policy == BackupPolicy(intervalHours: 6, retentionCount: 20))
    }

    @Test(arguments: ["enable", "configure"])
    func rejectsInvalidPolicies(_ subcommand: String) {
        let arguments = ["backup", subcommand] + (subcommand == "enable" ? ["--destination", "backups"] : [])
        for policy in [["0", "14"], ["24", "0"], ["-1", "14"], ["24", "-1"], ["49", "14"], ["24", "31"], ["1.5", "14"]] {
            #expect(throws: (any Error).self) {
                try Shisa.parseAsRoot(arguments + ["--interval-hours", policy[0], "--keep", policy[1]])
            }
        }
    }

    @Test func backupHelpExplainsThePolicyAndSkippedVersions() {
        let enable = Shisa.helpMessage(for: BackupEnableCommand.self)
        #expect(enable.contains("--interval-hours"))
        #expect(enable.contains("--keep"))
        #expect(enable.contains("existing folder"))
        let reference = CLIReference.markdown()
        #expect(reference.contains("### shisa backup configure"))
        #expect(reference.contains("Unchanged vault versions are skipped"))
        let now = Shisa.helpMessage(for: BackupNowCommand.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(now.contains("no new backup is saved"))
    }

    @Test(arguments: [
        ["backup", "enable"],
        ["backup", "configure"],
        ["backup", "configure", "--interval-hours", "24"],
        ["backup", "configure", "--keep", "14"],
        ["backup", "configure", "--interval-hours", "24", "--keep", "14", "--destination", "backups"],
        ["backup", "enable", "--destination", "backups", "--protection", "contents"],
        ["backup", "enable", "--destination", "backups", "--passphrase", "secret"],
        ["backup", "enable", "--destination", "backups", "--verify-key", "secret"],
        ["backup", "restore", "saved.shisabackup"],
        ["backup", "restore", "saved.shisabackup", "--output", "out", "--key", "secret"],
    ])
    func optionsRequirePathsAndRejectSecrets(_ arguments: [String]) {
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(arguments) }
    }

    @Test(arguments: [false, true])
    func restoresOfflineAndLeavesTheBackupIntact(_ encrypted: Bool) throws {
        let vault = try RecoverTests().makeVault(sizes: [12, 32])
        let first = vault.files[0]
        let replacement = Data("replacement".utf8)
        _ = try vault.store.update(fileID: first.entry.file.id, content: replacement)
        let deleted = vault.files[1]
        _ = try vault.store.delete(fileID: deleted.entry.file.id)
        vault.store.database.close()

        let key = try vault.key
        let direct = vault.home.url.appending(path: "direct-recovery")
        let directReport = try OfflineRecovery.recoverAll(from: vault.home.paths.databaseFile, key: key, destination: direct)
        let snapshot = try Data(contentsOf: vault.home.paths.databaseFile)
        let source = vault.home.url.appending(path: "backup")
        let backup = try encrypted ? BackupEncryption.seal(snapshot, recipient: key.publicKeys) : snapshot
        try backup.write(to: source)
        try FileManager.default.removeItem(at: vault.home.paths.supportDirectory)

        let output = vault.home.url.appending(path: "recovered")
        var prompts = 0
        let report = try BackupRestore.extract(from: source, to: output) {
            prompts += 1
            return key
        }
        #expect(prompts == 1)

        #expect(report == directReport)
        #expect(report.recovered.count == 3)
        #expect(try Data(contentsOf: output.appending(path: first.entry.file.id)) == replacement)
        #expect(try Data(contentsOf: output.appending(path: deleted.entry.file.id)) == deleted.content)
        let version = try #require(report.recovered.first { $0.hasPrefix("versions/") })
        #expect(try Data(contentsOf: output.appending(path: version)) == first.content)
        #expect(try mode(output.appending(path: version)) == 0o600)
        #expect(try mode(output) == 0o700)
        let metadata = try Data(contentsOf: output.appending(path: "manifest.json"))
        #expect(try metadata == Data(contentsOf: direct.appending(path: "manifest.json")))
        #expect(try Data(contentsOf: source) == backup)
    }

    @Test func refusesAnExistingOutputWithoutAskingForSecrets() throws {
        let home = try TempHome()
        let backup = home.url.appending(path: "backup")
        let output = home.url.appending(path: "existing")
        let data = Data("existing data".utf8)
        try data.write(to: output)

        #expect(throws: ClientError.conflict("the output path already exists: \(output.path(percentEncoded: false))")) {
            try BackupRestore.extract(from: backup, to: output) {
                Issue.record("Unexpected recovery key prompt")
                return try RecoveryKey.generate()
            }
        }
        #expect(try Data(contentsOf: output) == data)
    }

    @Test func aDamagedFileDoesNotLeavePartialPlaintextOutput() throws {
        let vault = try RecoverTests().makeVault(sizes: [12, 32])
        let source = vault.home.paths.databaseFile
        let connection = try SQLiteConnection(url: source, mode: .readWrite)
        try connection.run("UPDATE files SET ciphertext = ? WHERE id = ?", [.blob(Data()), .text(vault.files[1].entry.file.id)])
        try VaultDatabase.checkpoint(connection)
        connection.close()
        let output = vault.home.url.appending(path: "recovered")
        let before = try FileManager.default.contentsOfDirectory(atPath: vault.home.url.path()).sorted()

        #expect(throws: ClientError.self) {
            try BackupRestore.extract(from: source, to: output, recoveryKey: { try vault.key })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: vault.home.url.path()).sorted() == before)
    }

    @Test func aWrongRecoveryKeyDoesNotWriteFiles() throws {
        let vault = try RecoverTests().makeVault(sizes: [12])
        vault.store.database.close()
        let source = vault.home.url.appending(path: "backup")
        let output = vault.home.url.appending(path: "recovered")
        let snapshot = try Data(contentsOf: vault.home.paths.databaseFile)
        let archive = try BackupEncryption.seal(snapshot, recipient: vault.key.publicKeys)
        try archive.write(to: source)
        let wrongKey = try RecoveryKey.generate()

        #expect(throws: ClientError.self) {
            try BackupRestore.extract(from: source, to: output, recoveryKey: { wrongKey })
        }
        #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)))
    }
}
