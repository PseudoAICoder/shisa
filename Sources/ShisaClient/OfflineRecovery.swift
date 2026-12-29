import Darwin
import Foundation
import ShisaCore

public struct RecoveryReport: Equatable, Sendable {
    public internal(set) var recovered: [String] = []
    public internal(set) var failed: [String] = []
}

public enum OfflineRecovery {
    public static func databaseFile(from source: URL) -> URL {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: source.path(percentEncoded: false), isDirectory: &isDirectory), !isDirectory.boolValue {
            return source
        }
        return source.appending(path: VaultDatabase.fileName)
    }

    public static func recoverAll(from database: URL, key: RecoveryKey, destination: URL?) throws -> RecoveryReport {
        let entries: [RecoverableFile]
        do {
            entries = try VaultRecoveryReader.read(at: database)
        } catch {
            throw ClientError.failure("cannot read the vault: \(describeVaultError(error))")
        }
        guard !entries.isEmpty else { throw ClientError.failure("the vault has no files") }
        do {
            guard let destination else { return try recover(entries, key: key, in: nil).report }
            return try extract(to: destination, allowPartial: true) { (entries, key) }
        } catch let error as ClientError {
            throw error
        } catch {
            throw ClientError.failure(describeVaultError(error))
        }
    }

    static func extract(
        to output: URL, allowPartial: Bool, read: () throws -> (files: [RecoverableFile], key: RecoveryKey)
    ) throws -> RecoveryReport {
        let path = output.path(percentEncoded: false)
        let conflict = ClientError.conflict("the output path already exists: \(path)")
        var info = stat()
        guard lstat(path, &info) != 0 else { throw conflict }
        guard errno == ENOENT else { throw FileIOError.posix(operation: "stat", path: path, errno: errno) }

        let (entries, key) = try read()
        return try withPrivateTemporaryDirectory(in: output.deletingLastPathComponent()) { temporary in
            let (report, manifest) = try recover(entries, key: key, in: temporary)
            if !report.failed.isEmpty {
                guard allowPartial else {
                    throw ClientError.failure("Shisa could not recover all files. Shisa did not create the output folder.\n"
                        + report.failed.joined(separator: "\n"))
                }
                guard !report.recovered.isEmpty else { return report }
            }

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let metadata = try encoder.encode(manifest)
            try metadata.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: temporary.appending(path: "manifest.json")) }
            do {
                try FileIO.renameExclusively(from: temporary, to: output)
            } catch FileIOError.posix(_, _, EEXIST) {
                throw conflict
            }
            return report
        }
    }

    static func withPrivateTemporaryDirectory<Result>(in parent: URL, _ perform: (URL) throws -> Result) throws -> Result {
        let directory = parent.appending(path: ".shisa-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        let path = directory.path(percentEncoded: false)
        guard mkdir(path, FileIO.directoryMode) == 0 else {
            throw FileIOError.posix(operation: "mkdir", path: path, errno: errno)
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        return try perform(directory)
    }

    private static func recover(
        _ entries: [RecoverableFile], key: RecoveryKey, in directory: URL?
    ) throws -> (report: RecoveryReport, manifest: RecoveryManifest) {
        var report = RecoveryReport()
        var manifest = RecoveryManifest()
        for entry in entries {
            let id = entry.file.id
            let label = entry.links.first?.path ?? entry.file.name
            let filePath = VaultID.isValid(id) ? id : nil
            let path = try recoverOne(entry.ciphertext, fileID: id, key: key, label: label,
                                      path: filePath, directory: directory, report: &report)
            let versions = try entry.versions.map { kept in
                let version = kept.version
                let versionPath = filePath.flatMap { VaultID.isValid(version.id) ? "versions/\($0)/\(version.id)" : nil }
                let versionLabel = "\(label) (old content, replaced \(version.replaced.formatted(.iso8601)))"
                let path = try recoverOne(kept.ciphertext, fileID: id, key: key, label: versionLabel,
                                          path: versionPath, directory: directory, report: &report)
                return RecoveryManifest.Version(version, path: path)
            }
            if directory != nil {
                manifest.files[id] = RecoveryManifest.File(entry, path: path, versions: versions)
            }
        }
        return (report, manifest)
    }

    private static func recoverOne(
        _ ciphertext: Data, fileID: String, key: RecoveryKey, label: String, path: String?, directory: URL?,
        report: inout RecoveryReport
    ) throws -> String? {
        let plaintext: SecureBytes
        do {
            guard directory == nil || path != nil else { throw ClientError.failure("the vault has an invalid file or version ID") }
            let document = try StoreDocument.decode(ciphertext)
            plaintext = try StoreCrypto.decrypt(document, expectedID: fileID, recovery: key)
        } catch let error as ClientError {
            report.failed.append("\(label): \(error.message)")
            return nil
        } catch {
            report.failed.append("\(label): \(describeVaultError(error))")
            return nil
        }
        defer { plaintext.wipe() }

        guard let directory, let path else {
            report.recovered.append(label)
            return nil
        }
        let target = directory.appending(path: path)
        if path != fileID {
            try FileIO.ensureDirectory(target.deletingLastPathComponent())
        }
        try plaintext.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: target) }
        report.recovered.append(path)
        return path
    }
}

private struct RecoveryManifest: Encodable {
    let formatVersion = 1
    var files: [String: File] = [:]

    struct File: Encodable {
        let path: String?
        let name: String
        let size: Int
        let mode: UInt16
        let groups: [String]
        let added: Date
        let updated: Date
        let state: FileState
        let deletedAt: Date?
        let linkPaths: [String]
        let versions: [Version]

        init(_ entry: RecoverableFile, path: String?, versions: [Version]) {
            self.path = path
            name = entry.file.name
            size = entry.file.size
            mode = entry.file.mode
            groups = entry.file.groups
            added = entry.file.added
            updated = entry.file.updated
            state = entry.file.state
            deletedAt = entry.file.deletedAt
            linkPaths = entry.links.map(\.path)
            self.versions = versions
        }
    }

    struct Version: Encodable {
        let id: String
        let path: String?
        let size: Int
        let stored: Date
        let replaced: Date
        let cause: VersionCause

        init(_ version: VaultVersion, path: String?) {
            id = version.id
            self.path = path
            size = version.size
            stored = version.stored
            replaced = version.replaced
            cause = version.cause
        }
    }
}
