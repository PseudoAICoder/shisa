import ArgumentParser
import CryptoKit
import Darwin
import Foundation
import ShisaClient
import ShisaCore

struct RecoveryReport: Equatable {
    var recovered: [String] = []
    var failed: [String] = []
}

enum Recovery {
    static func readKey(_ argument: String = "-") throws -> RecoveryKey {
        let text: String
        if argument != "-" {
            text = argument
        } else if isatty(STDIN_FILENO) == 1 {
            text = try SecretPrompt.readLine(prompt: "Recovery key (not shown): ")
        } else {
            text = String(decoding: try StandardInput.read(limit: 4096, limitError: "the recovery key input is too long"), as: UTF8.self)
        }
        return try parseKey(text)
    }

    static func parseKey(_ text: String) throws -> RecoveryKey {
        do {
            return try RecoveryKey.parse(text)
        } catch let error as RecoveryKeyError {
            throw ClientError.usage(error.description)
        }
    }

    static func relativePath(for entryPath: String) throws -> String {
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

    static func safeName(_ name: String, fallback: String) -> String {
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

    static func databaseFile(from source: URL) -> URL {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: source.path(percentEncoded: false), isDirectory: &isDirectory), !isDirectory.boolValue {
            return source
        }
        return source.appending(path: VaultDatabase.fileName)
    }

    static func recoverAll(from database: URL, key: RecoveryKey, destination: URL?) throws -> RecoveryReport {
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

struct RecoverCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: ["Use it when this Mac's keys are lost, or to read a vault copy from a backup. With --key -, it reads the key from the terminal without showing it, or from standard input.",
                  "Each file goes to its path below the folder. Deleted files go under `_deleted/`, and active files that have no link under `_unlinked/`. Old content that Shisa kept when a file got new content goes under `_versions/<file id>/`, with the time it was replaced in the name."],
        changes: "writes plain copies of the files into the folder (mode 0600). With --verify, nothing. The vault is only read.",
        person: PersonStep(action: "Give the recovery key. An agent must not handle the recovery key.", enforcedBy: "the recovery key"),
        daemon: .notUsed,
        examples: [
            Example(command: "shisa recover --key - --verify", result: "Check that the key you type decrypts every file. Write nothing."),
            Example(command: "shisa recover --key - --from /Volumes/Backup/shisa --to ~/recovered", result: "Decrypt a backup copy of the vault into ~/recovered."),
        ],
        exits: [.failure, .usage, .needsTerminal],
        exitNote: "1 also means that the key did not decrypt every file.")

    static let configuration = CommandConfiguration(
        commandName: "recover",
        abstract: "Decrypt every entry with the recovery key into a folder. Needs no daemon and no Secure Enclave key.",
        discussion: doc.discussion
    )

    @Option(help: ArgumentHelp("The recovery key, SHRK-2-..., or - to read it from standard input.", valueName: "key")) var key: String
    @Option(name: .customLong("to"), help: ArgumentHelp("Folder to write the plain files into.", valueName: "folder")) var destination: String = "shisa-recovered"
    @Flag(help: "Only check that the key decrypts every file; write nothing.") var verify = false
    @Option(name: .customLong("from"), help: ArgumentHelp("A vault folder (or its vault.sqlite, or a vault.sqlite.e<N> copy kept by an epoch change) to read, such as a copy from a backup; it is opened read-only (default: ~/Library/Application Support/shisa).", valueName: "vault")) var source: String?

    func run() throws {
        let paths = ClientPaths.current()
        let recoveryKey = try Recovery.readKey(key)
        let folder = ClientPaths.absolute(destination, paths: paths)
        let database = source.map { Recovery.databaseFile(from: ClientPaths.absolute($0, paths: paths)) } ?? paths.databaseFile
        let report = try Recovery.recoverAll(from: database, key: recoveryKey, destination: verify ? nil : folder)
        for failure in report.failed { Console.error("shisa: could not recover \(failure)") }
        let total = report.recovered.count + report.failed.count
        if verify {
            Console.out("The recovery key decrypts \(report.recovered.count) of \(total) files. Nothing was written.")
        } else {
            for path in report.recovered { Console.out("Recovered \(path)") }
            Console.out("\(report.recovered.count) of \(total) files written to \(folder.path(percentEncoded: false)) (mode 0600).")
        }
        if !report.failed.isEmpty { throw ExitCode(ExitStatus.failure) }
    }
}
