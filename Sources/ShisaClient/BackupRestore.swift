import Darwin
import Foundation
import ShisaCore

public enum BackupRestore {
    private static let sqliteHeader = Data("SQLite format 3\u{0}".utf8)

    public static func extract(
        from source: URL,
        to output: URL,
        recoveryKey: () throws -> RecoveryKey
    ) throws -> RecoveryReport {
        do {
            return try OfflineRecovery.extract(to: output, allowPartial: false) {
                try readBackup(from: source, recoveryKey: recoveryKey)
            }
        } catch {
            throw restoreError(error)
        }
    }

    private static func restoreError(_ error: any Error) -> ClientError {
        switch error {
        case let error as ClientError: error
        case let error as BackupEncryptionError: .failure(error.localizedDescription)
        default: .failure(describeVaultError(error))
        }
    }

    private static func readBackup(
        from source: URL,
        recoveryKey: () throws -> RecoveryKey
    ) throws -> (files: [RecoverableFile], key: RecoveryKey) {
        let (file, size) = try openSource(source)
        defer { try? file.close() }
        let header = try file.read(upToCount: sqliteHeader.count) ?? Data()
        if BackupEncryption.isArchive(header) {
            try file.seek(toOffset: 0)
            let archive = try file.read(upToCount: size) ?? Data()
            let key = try recoveryKey()
            var snapshot = try BackupEncryption.open(archive, recovery: key)
            defer { snapshot.resetBytes(in: snapshot.startIndex..<snapshot.endIndex) }
            guard snapshot.starts(with: sqliteHeader) else { throw ClientError.failure("the backup does not contain a vault database") }
            return try OfflineRecovery.withPrivateTemporaryDirectory(in: FileManager.default.temporaryDirectory) { temporary in
                let database = temporary.appending(path: VaultDatabase.fileName)
                try snapshot.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: database) }
                return try readDatabase(database, recoveryKey: { key })
            }
        }
        guard header == sqliteHeader else { throw ClientError.failure("unrecognized backup format") }
        return try readDatabase(source, recoveryKey: recoveryKey)
    }

    private static func readDatabase(
        _ database: URL,
        recoveryKey: () throws -> RecoveryKey
    ) throws -> (files: [RecoverableFile], key: RecoveryKey) {
        let expectedKeys = try VaultRecoveryReader.recoveryPublicKeys(at: database)
        let files = try VaultRecoveryReader.read(at: database)
        let key = try recoveryKey()
        guard key.publicKeys == expectedKeys else { throw ClientError.failure("the recovery key does not belong to this backup") }
        return (files, key)
    }

    private static func openSource(_ source: URL) throws -> (FileHandle, Int) {
        let path = source.path(percentEncoded: false)
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { throw ClientError.notFound("no backup file at \(path)") }
            throw FileIOError.posix(operation: "open", path: path, errno: code)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw FileIOError.posix(operation: "stat", path: path, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw VaultStoreError.notRegularFile(path) }
        guard info.st_size >= 0, info.st_size <= Int.max / 2 else { throw FileIOError.tooLarge(path: path) }
        return (file, Int(info.st_size))
    }
}
