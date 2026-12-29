import Foundation
import ShisaCore
import Testing

@Suite struct BackupEncryptionTests {
    private let passphrase = "Îles and rivers 123"
    private let snapshot = Data("SQLite format 3\0/secret/file.txt".utf8)

    @Test func unattendedBackupsUseFreshKeysAndRestoreIndependently() throws {
        let encryption = try BackupEncryption.create(passphrase: passphrase)
        let settings = try JSONEncoder().encode(encryption)
        #expect(settings.range(of: Data(passphrase.utf8)) == nil)
        let restored = try JSONDecoder().decode(BackupEncryption.self, from: settings)
        #expect(restored == encryption)
        let first = try encryption.seal(snapshot)
        let second = try restored.seal(snapshot)
        #expect(BackupEncryption.isArchive(first))
        #expect(!BackupEncryption.isArchive(snapshot))
        #expect(first.range(of: snapshot) == nil)
        #expect(first.range(of: Data(passphrase.utf8)) == nil)
        #expect(first.dropLast(snapshot.count + 28) != second.dropLast(snapshot.count + 28))
        let decomposed = passphrase.decomposedStringWithCanonicalMapping
        #expect(try BackupEncryption.open(first, passphrase: decomposed) == snapshot)
        #expect(try BackupEncryption.open(second, passphrase: passphrase) == snapshot)
    }

    @Test func passphraseChangeLeavesExistingFilesIndependent() throws {
        let other = "another backup passphrase"
        let old = try BackupEncryption.create(passphrase: passphrase).seal(snapshot)
        let new = try BackupEncryption.create(passphrase: other).seal(snapshot)
        #expect(throws: BackupEncryptionError.authenticationFailed) {
            try BackupEncryption.open(old, passphrase: other)
        }
        #expect(throws: BackupEncryptionError.authenticationFailed) {
            try BackupEncryption.open(new, passphrase: passphrase)
        }
        #expect(try BackupEncryption.open(old, passphrase: passphrase) == snapshot)
        #expect(try BackupEncryption.open(new, passphrase: other) == snapshot)
        #expect(throws: BackupEncryptionError.emptyPassphrase) {
            try BackupEncryption.create(passphrase: "")
        }
    }

    @Test func rejectsDamagedArchivesAndUnknownParameters() throws {
        let archive = try BackupEncryption.create(passphrase: passphrase).seal(snapshot)
        #expect(throws: BackupEncryptionError.invalidFormat) {
            try BackupEncryption.open(archive.prefix(128), passphrase: passphrase)
        }
        let magicSize = "SHISABACKUP".utf8.count
        for index in [0, magicSize, magicSize + 1, magicSize + 2] {
            var damaged = archive
            damaged[index] ^= 1
            #expect(throws: BackupEncryptionError.invalidFormat) {
                try BackupEncryption.open(damaged, passphrase: passphrase)
            }
        }
        for index in [magicSize + 6, archive.count / 2, archive.count - snapshot.count - 29, archive.count - 1] {
            var damaged = archive
            damaged[index] ^= 1
            #expect(throws: BackupEncryptionError.authenticationFailed) {
                try BackupEncryption.open(damaged, passphrase: passphrase)
            }
        }
    }
}
