import ArgumentParser
import Foundation
import ShisaClient

struct BackupRestoreCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: [
            "Restore works before vault setup and while the daemon is off. Give a backup file and a new output folder inside an existing folder.",
            "Shisa writes plaintext files. It puts deleted files under _deleted, files with no link under _unlinked, and old contents under _versions.",
        ],
        changes: "writes the recovered files to a new folder with access for your user only. It reads the backup.",
        person: PersonStep(action: "Enter the vault recovery key yourself.", enforcedBy: "a hidden terminal prompt"),
        daemon: .notUsed,
        examples: [
            Example(command: "shisa backup restore saved.shisabackup --output recovered", result: "Extract the saved files to the new recovered folder."),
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
                                               recoveryKey: SecretPrompt.recoveryKey)
        for path in report.recovered { Console.out("Recovered \(path)") }
        Console.out("Recovered \(report.recovered.count) files to \(destination.path(percentEncoded: false)).")
    }
}
