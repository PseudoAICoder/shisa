import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

extension ItemArgument {
    static func fileID(_ text: String) throws -> String {
        guard VaultID.isValid(text) else { throw ValidationError("\(text) is not a file id (16 hex digits, as `shisa list` shows)") }
        return text
    }
}

struct DeleteCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["To get the plain file back instead, use `shisa unprotect`."],
        changes: "marks the file deleted. Its links read as 'No such file or directory'. The encrypted copy stays until `shisa purge`.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa delete ~/.netrc", result: "Mark the file behind ~/.netrc deleted."),
            Example(command: "shisa delete --id 3f9a0c1d2e4b5a67", result: "The same, by file id."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Mark a file deleted: its links then read as 'No such file or directory'. `shisa undelete` reverses it.",
        discussion: doc.discussion
    )

    @Argument(help: "A link's path, a link id or a file id.") var target: String?
    @Option(help: "Use this file id even if a local file has the same name.") var id: String?

    func validate() throws {
        guard (target == nil) != (id == nil) else { throw ValidationError("Give one target or --id ID.") }
        if let id { _ = try ItemArgument.fileID(id) }
    }

    func run(using client: VaultClient) throws {
        guard let reference = id.map(ItemRef.id) ?? target.map({ ItemArgument.reference($0, paths: client.paths) }) else {
            throw ValidationError("Give one target or --id ID.")
        }
        try client.delete(reference).lines.forEach(Console.out)
    }
}

struct UndeleteCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "When the link is gone (you removed it, or moved it to the Trash, and Shisa marked the file deleted), undelete puts the link back at the path that the file had.",
            "Undelete refuses a file with no link, such as a file that `shisa unprotect` turned back into a plain file. It also refuses when another file now uses the path, or when the folder of the path is missing. When a plain file is at the path, run `shisa protect PATH` instead: after Touch ID, the plain file becomes the new content of the deleted file.",
            "Undelete asks for Touch ID first. A deleted file keeps its groups, and the prompt names them, because the file goes back in them and can unlock with their other files. A refused prompt leaves the file deleted.",
        ],
        changes: "marks the file active and, when the link is gone, makes the link again. Its link reads again, with Touch ID.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa undelete 3f9a0c1d2e4b5a67", result: "Bring back the deleted file 3f9a0c1d2e4b5a67."),
            Example(command: "shisa undelete ~/.aws/credentials", result: "Bring back the deleted file that had this path, and put its link back."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound, .conflict])

    static let configuration = CommandConfiguration(commandName: "undelete", abstract: "Make a deleted file active again and put its link back.", discussion: doc.discussion)

    @Argument(help: "The file id, or the path that the deleted file had.") var target: String

    func run(using client: VaultClient) throws {
        try client.undelete(ItemArgument.deletedReference(target, paths: client.paths)).lines.forEach(Console.out)
    }
}

struct PurgeCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "Only deleted files can be purged. This cannot be undone: not even the recovery key brings a purged file back.",
            "With --versions, purge removes the old content that Shisa keeps each time a file gets new content (`shisa update`, or a re-import after a tool rewrote the file). Name file ids to remove only their old versions; name none to remove all old versions. The files themselves stay.",
        ],
        changes: "removes the files' records and encrypted copies from the vault. With --versions, removes only old versions.",
        person: PersonStep(action: "Type `purge` to confirm, or agree to --yes, which skips only that question. Then approve with Touch ID. It cannot be undone.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa purge 3f9a0c1d2e4b5a67", result: "Remove that deleted file for good, after you type `purge` and approve with Touch ID."),
            Example(command: "shisa purge --deleted --yes", result: "Remove every deleted file after one Touch ID prompt, with no typed question."),
            Example(command: "shisa purge --versions 3f9a0c1d2e4b5a67", result: "Remove the old versions of that file, after you type `purge` and approve with Touch ID."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound, .conflict, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "purge",
        abstract: "Remove deleted files and their encrypted copies for good. Asks for confirmation.",
        discussion: doc.discussion
    )
    static let confirmationWord = "purge"

    @Argument(help: "File ids of deleted files, or with --versions, of files whose old versions to remove.") var ids: [String] = []
    @Flag(name: .customLong("deleted"), help: "Purge every deleted file.") var allDeleted = false
    @Flag(name: .customLong("versions"), help: "Purge old versions instead of files: of the named files, or of all files.") var versions = false
    @Flag(name: .customLong("yes"), help: "Do not ask for confirmation.") var yes = false

    func validate() throws {
        guard !(versions && allDeleted) else { throw ValidationError("use --versions or --deleted, not both") }
        guard !ids.isEmpty || allDeleted || versions else { throw ValidationError("name file ids, or use --deleted or --versions") }
        for id in ids { _ = try ItemArgument.fileID(id) }
    }

    func run(using client: VaultClient) throws {
        if versions {
            let items = try client.filesWithOldVersions(ids: ids)
            if !items.isEmpty { try confirm(PurgeText.versionLines(items)) }
            try client.purgeVersions(items).lines.forEach(Console.out)
        } else {
            let entries = try client.purgeableFiles(ids: ids, allDeleted: allDeleted)
            if !entries.isEmpty { try confirm(PurgeText.fileLines(entries)) }
            try client.purge(entries).lines.forEach(Console.out)
        }
    }

    private func confirm(_ lines: [String]) throws {
        guard !yes else { return }
        guard isatty(STDIN_FILENO) == 1 else { throw ClientError.needsTerminal("purge needs confirmation; run it in a terminal or add --yes") }
        let confirmed = Self.confirm(
            lines, prompt: { FileHandle.standardOutput.write(Data($0.utf8)) }, readLine: { Swift.readLine() }
        )
        guard confirmed else { throw ClientError.failure("nothing was purged") }
    }

    static func confirm(_ lines: [String], prompt: (String) -> Void, readLine: () -> String?) -> Bool {
        prompt(lines.map { $0 + "\n" }.joined() + "Type \(confirmationWord) to go on: ")
        return readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == confirmationWord
    }
}
