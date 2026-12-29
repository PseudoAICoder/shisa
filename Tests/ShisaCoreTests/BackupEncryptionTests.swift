import Foundation
import Testing
@testable import ShisaCore

@Suite struct BackupEncryptionTests {
    @Test func independentArchives() throws {
        let key = try RecoveryKey.generate()
        let snapshot = Data("sensitive path".utf8)
        let archive = try BackupEncryption.seal(snapshot, recipient: key.publicKeys)
        #expect(try BackupEncryption.seal(snapshot, recipient: key.publicKeys) != archive)
        #expect(try BackupEncryption.open(archive, recovery: key) == snapshot)
        #expect(throws: BackupEncryptionError.authenticationFailed) {
            try BackupEncryption.open(archive, recovery: RecoveryKey.generate())
        }
        for offset in [0, 11, 12, 1580, 1612, archive.count - 1] {
            var damaged = archive
            damaged[offset] ^= 1
            #expect(throws: BackupEncryptionError.self) { try BackupEncryption.open(damaged, recovery: key) }
        }
        #expect(throws: BackupEncryptionError.invalidFormat) {
            try BackupEncryption.open(archive.prefix(128), recovery: key)
        }
    }

    @Test func verificationSendsOnlyPublicKeys() throws {
        let key = try RecoveryKey.generate()
        let request = ControlRequest.backup(.enable(destination: "/tmp", verification: key.publicKeys))
        let encoded = try ControlCoding.encode(request)
        #expect(encoded.range(of: Data(key.text.utf8)) == nil)
        #expect(try ControlCoding.decode(ControlRequest.self, from: encoded) == request)
    }
}
