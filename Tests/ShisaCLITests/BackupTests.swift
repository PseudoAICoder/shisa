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
    }

    @Test(arguments: [
        ["backup", "enable"],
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

        let snapshot = try Data(contentsOf: vault.home.paths.databaseFile)
        let source = vault.home.url.appending(path: "backup")
        let key = try vault.key
        let backup = try encrypted ? BackupEncryption.seal(snapshot, recipient: key.publicKeys) : snapshot
        try backup.write(to: source)
        try FileManager.default.removeItem(at: vault.home.paths.supportDirectory)

        let output = vault.home.url.appending(path: "recovered")
        let preview = try BackupRestore.preview(from: source, key: key)
        #expect(Set(preview.map { $0.file.id }) == Set([first.entry.file.id, deleted.entry.file.id]))
        #expect(preview.first { $0.file.id == first.entry.file.id }?.versions.count == 1)
        #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)))
        var prompts = 0
        let report = try BackupRestore.extract(from: source, to: output) {
            prompts += 1
            return key
        }
        #expect(prompts == 1)

        #expect(report.recovered.count == 3)
        #expect(try Data(contentsOf: output.appending(path: ".dir0/credentials")) == replacement)
        #expect(try Data(contentsOf: output.appending(path: "_deleted/\(deleted.entry.file.id)/credentials")) == deleted.content)
        let versions = output.appending(path: "_versions/\(first.entry.file.id)")
        let version = try #require(FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil).first)
        #expect(try Data(contentsOf: version) == first.content)
        #expect(try mode(version) == 0o600)
        #expect(try mode(output) == 0o700)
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
            try BackupRestore.preview(from: source, key: wrongKey)
        }
        #expect(throws: ClientError.self) {
            try BackupRestore.extract(from: source, to: output, recoveryKey: { wrongKey })
        }
        #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)))
    }
}
