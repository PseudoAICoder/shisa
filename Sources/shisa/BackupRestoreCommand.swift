import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

struct BackupRestoreCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: [
            "Restore works before vault setup and while the daemon is off. Give a backup file and a new output folder inside an existing folder.",
            "Shisa writes plaintext files. It puts deleted files under _deleted, files with no link under _unlinked, and old contents under _versions.",
        ],
        changes: "writes the recovered files to a new folder with access for your user only. It reads the backup.",
        person: PersonStep(action: "Enter the recovery key and, for an entire backup, the backup passphrase. An agent must let the person enter the secrets.", enforcedBy: "hidden terminal prompts"),
        daemon: .notUsed,
        examples: [
            Example(command: "shisa backup restore saved.sqlite --output recovered", result: "Extract the saved files to the new recovered folder."),
        ],
        exits: [.failure, .usage, .notFound, .conflict, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "restore",
        abstract: "Extract plaintext files from a backup without the daemon.",
        discussion: doc.discussion
    )

    @Argument(help: ArgumentHelp("A vault backup file.", valueName: "file")) var file: String
    @Option(help: ArgumentHelp("A new folder for the extracted plaintext files.", valueName: "directory")) var output: String

    func run() throws {
        let paths = ClientPaths.current()
        let source = ClientPaths.absolute(file, paths: paths)
        let destination = ClientPaths.absolute(output, paths: paths)
        Console.error("shisa: restore writes plaintext files to \(destination.path(percentEncoded: false)).")
        let report = try BackupRestore.extract(from: source, to: destination,
                                               passphrase: { try SecretPrompt.backupPassphrase() },
                                               recoveryKey: SecretPrompt.backupRecoveryKey)
        for path in report.recovered { Console.out("Recovered \(path)") }
        Console.out("Recovered \(report.recovered.count) files to \(destination.path(percentEncoded: false)).")
    }
}

enum BackupRestore {
    private static let sqliteHeader = Data("SQLite format 3\u{0}".utf8)

    static func extract(
        from source: URL,
        to output: URL,
        passphrase: () throws -> String,
        recoveryKey: () throws -> RecoveryKey
    ) throws -> RecoveryReport {
        do {
            try requireUnusedOutput(output)
            let (file, size) = try openSource(source)
            defer { try? file.close() }
            let header = try file.read(upToCount: sqliteHeader.count) ?? Data()
            if BackupEncryption.isArchive(header) {
                let phrase = try passphrase()
                try file.seek(toOffset: 0)
                let archive = try file.read(upToCount: size) ?? Data()
                let snapshot = try BackupEncryption.open(archive, passphrase: phrase)
                guard snapshot.starts(with: sqliteHeader) else { throw ClientError.failure("the backup does not contain a vault database") }
                return try withTemporaryDirectory(in: FileManager.default.temporaryDirectory) { temporary in
                    let database = temporary.appending(path: VaultDatabase.fileName)
                    try snapshot.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: database) }
                    return try extractDatabase(database, to: output, recoveryKey: recoveryKey)
                }
            }
            guard header == sqliteHeader else { throw ClientError.failure("unrecognized backup format") }
            return try extractDatabase(source, to: output, recoveryKey: recoveryKey)
        } catch let error as ClientError {
            throw error
        } catch let error as BackupEncryptionError {
            throw ClientError.failure(error.localizedDescription)
        } catch {
            throw ClientError.failure(describeVaultError(error))
        }
    }

    private static func extractDatabase(_ database: URL, to output: URL, recoveryKey: () throws -> RecoveryKey) throws -> RecoveryReport {
        let expectedKeys = try VaultRecoveryReader.recoveryPublicKeys(at: database)
        let entries = try VaultRecoveryReader.read(at: database)
        let key = try recoveryKey()
        guard key.publicKeys == expectedKeys else { throw ClientError.failure("the recovery key does not belong to this backup") }

        return try withTemporaryDirectory(in: output.deletingLastPathComponent()) { temporary in
            let report = Recovery.recoverAll(entries, key: key, destination: temporary)
            guard report.failed.isEmpty else {
                throw ClientError.failure("could not recover all files. Nothing was written to the output folder.\n"
                    + report.failed.joined(separator: "\n"))
            }
            do {
                try FileIO.renameExclusively(from: temporary, to: output)
            } catch FileIOError.posix(_, _, EEXIST) {
                throw outputExists(output)
            }
            return report
        }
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
