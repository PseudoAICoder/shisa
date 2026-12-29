import Foundation
import ShisaCore

public struct RecoveryReport: Equatable, Sendable {
    public internal(set) var recovered: [String] = []
    public internal(set) var failed: [String] = []
}

public enum OfflineRecovery {
    package static func relativePath(for entryPath: String) throws -> String {
        guard entryPath != "~" else { throw ClientError.failure("the vault holds an unsafe path: \(entryPath)") }
        var components: [Substring] = []
        let stripped = entryPath.hasPrefix("~/") ? String(entryPath.dropFirst(2)) : entryPath
        for part in stripped.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            guard part != "..", !part.contains("\u{0}") else { throw ClientError.failure("the vault holds an unsafe path: \(entryPath)") }
            components.append(part)
        }
        guard !components.isEmpty else { throw ClientError.failure("the vault holds an empty path") }
        let prefix = entryPath.hasPrefix("~/") ? "" : "_absolute/"
        return prefix + components.joined(separator: "/")
    }

    package static func safeName(_ name: String, fallback: String) -> String {
        let usable = !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\u{0}")
        return usable ? name : fallback
    }

    static func relativePath(for entry: RecoverableFile) throws -> String {
        let file = entry.file
        switch file.state {
        case .active:
            if let link = entry.links.first { return try relativePath(for: link.path) }
            return "_unlinked/\(file.id)/\(safeName(file.name, fallback: file.id))"
        case .deleted:
            return "_deleted/\(file.id)/\(safeName(file.name, fallback: file.id))"
        }
    }

    static func relativePath(for version: VaultVersion, of file: VaultFile) throws -> String {
        guard VaultID.isValid(version.id) else { throw ClientError.failure("the vault holds an invalid version ID") }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "_versions/\(file.id)/\(formatter.string(from: version.replaced))-\(version.id)-\(safeName(file.name, fallback: file.id))"
    }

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
        return recoverAll(entries, key: key, destination: destination)
    }

    static func recoverAll(_ entries: [RecoverableFile], key: RecoveryKey, destination: URL?) -> RecoveryReport {
        var report = RecoveryReport()
        for entry in entries {
            let label = entry.links.first?.path ?? entry.file.name
            var sealed = [(label, entry.ciphertext, { try relativePath(for: entry) })]
            for kept in entry.versions {
                sealed.append(("\(label) (old content, replaced \(kept.version.replaced.formatted(.iso8601)))", kept.ciphertext,
                               { try relativePath(for: kept.version, of: entry.file) }))
            }
            for (name, ciphertext, location) in sealed {
                do {
                    try recoverOne(ciphertext, fileID: entry.file.id, key: key, to: destination.map { $0.appending(path: try location()) })
                    report.recovered.append(name)
                } catch {
                    report.failed.append("\(name): \(describeVaultError(error))")
                }
            }
        }
        return report
    }

    private static func recoverOne(_ ciphertext: Data, fileID: String, key: RecoveryKey, to target: URL?) throws {
        let document = try StoreDocument.decode(ciphertext)
        let plaintext = try StoreCrypto.decrypt(document, expectedID: fileID, recovery: key)
        defer { plaintext.wipe() }
        guard let target else { return }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try plaintext.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: target) }
    }
}
