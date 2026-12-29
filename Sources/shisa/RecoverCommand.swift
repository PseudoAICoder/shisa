import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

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
}

struct RecoverCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: ["Use it when this Mac's keys are lost, or to read a vault copy from a backup. With --key -, it reads the key from the terminal without showing it, or from standard input.",
                  "Shisa names each plaintext file by its Shisa ID. It saves older versions under versions/<file-id>/<version-id>. See manifest.json for the original link paths, file state, and version paths."],
        changes: "writes plaintext files and manifest.json to a new private folder. With --verify, it reads the vault and writes nothing.",
        person: PersonStep(action: "Give the recovery key. An agent must not handle the recovery key.", enforcedBy: "the recovery key"),
        daemon: .notUsed,
        examples: [
            Example(command: "shisa recover --key - --verify", result: "Check that the key you type decrypts every file. Write nothing."),
            Example(command: "shisa recover --key - --from /Volumes/Backup/shisa --to ~/recovered", result: "Decrypt a backup copy of the vault into ~/recovered."),
        ],
        exits: [.failure, .usage, .conflict, .needsTerminal],
        exitNote: "Exit code 1 also applies when Shisa can recover only some files. The output then contains the files it could recover.")

    static let configuration = CommandConfiguration(
        commandName: "recover",
        abstract: "Decrypt every entry with the recovery key into a folder. Needs no daemon and no Secure Enclave key.",
        discussion: doc.discussion
    )

    @Option(help: ArgumentHelp("The recovery key, SHRK-2-..., or - to read it from standard input.", valueName: "key")) var key: String
    @Option(name: .customLong("to"), help: ArgumentHelp("A new folder inside an existing folder for the plaintext files and manifest.", valueName: "folder")) var destination: String = "shisa-recovered"
    @Flag(help: "Only check that the key decrypts every file; write nothing.") var verify = false
    @Option(name: .customLong("from"), help: ArgumentHelp("A vault folder (or its vault.sqlite, or a vault.sqlite.e<N> copy kept by an epoch change) to read, such as a copy from a backup; it is opened read-only (default: ~/Library/Application Support/shisa).", valueName: "vault")) var source: String?

    func run() throws {
        let paths = ClientPaths.current()
        let recoveryKey = try Recovery.readKey(key)
        let folder = ClientPaths.absolute(destination, paths: paths)
        let database = source.map { OfflineRecovery.databaseFile(from: ClientPaths.absolute($0, paths: paths)) } ?? paths.databaseFile
        let report = try OfflineRecovery.recoverAll(from: database, key: recoveryKey, destination: verify ? nil : folder)
        for failure in report.failed { Console.error("shisa: could not recover \(failure)") }
        let total = report.recovered.count + report.failed.count
        if verify {
            Console.out("The recovery key decrypts \(report.recovered.count) of \(total) files. Nothing was written.")
        } else if report.recovered.isEmpty {
            Console.out("No files were recovered. Shisa did not create the output folder.")
        } else {
            for path in report.recovered { Console.out("Recovered \(path)") }
            Console.out("\(report.recovered.count) of \(total) files written to \(folder.path(percentEncoded: false)) (mode 0600).")
        }
        if !report.failed.isEmpty { throw ExitCode(ExitStatus.failure) }
    }
}
