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
            try requireUnusedOutput(output)
            let (entries, key) = try readBackup(from: source, recoveryKey: recoveryKey)
            return try withTemporaryDirectory(in: output.deletingLastPathComponent()) { temporary in
                let report = OfflineRecovery.recoverAll(entries, key: key, destination: temporary)
                guard report.failed.isEmpty else {
                    throw ClientError.failure("Could not recover all files. The output folder was not created.\n"
                        + report.failed.joined(separator: "\n"))
                }
                do {
                    try FileIO.renameExclusively(from: temporary, to: output)
                } catch FileIOError.posix(_, _, EEXIST) {
                    throw outputExists(output)
                }
                return report
            }
        } catch {
            throw restoreError(error)
        }
    }

    public static func preview(from source: URL, key: RecoveryKey) throws -> [RecoverableFile] {
        do {
            return try readBackup(from: source, recoveryKey: { key }).files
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
            return try withTemporaryDirectory(in: FileManager.default.temporaryDirectory) { temporary in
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

    private static func withTemporaryDirectory<Result>(in parent: URL, _ perform: (URL) throws -> Result) throws -> Result {
        let directory = parent.appending(path: ".shisa-restore-\(UUID().uuidString)", directoryHint: .isDirectory)
        let path = directory.path(percentEncoded: false)
        guard mkdir(path, FileIO.directoryMode) == 0 else {
            throw FileIOError.posix(operation: "mkdir", path: path, errno: errno)
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        return try perform(directory)
    }

    private static func requireUnusedOutput(_ output: URL) throws {
        let path = output.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) != 0 else { throw outputExists(output) }
        guard errno == ENOENT else { throw FileIOError.posix(operation: "stat", path: path, errno: errno) }
    }

    private static func outputExists(_ output: URL) -> ClientError {
        .conflict("the output path already exists: \(output.path(percentEncoded: false))")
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
