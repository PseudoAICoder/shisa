import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

extension GroupText {
    static func validate(_ names: [String]) throws {
        for name in names {
            do {
                try GroupName.validate(name)
            } catch let error as GroupNameError {
                throw ValidationError(error.description)
            }
        }
    }
}

struct GroupsCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: [
            "A file can be in any number of groups. `shisa approve -g GROUP` and `shisa run -g GROUP` name every file of a group. Give groups to a new file with `shisa protect PATH -g GROUP`, and to files that are already protected with `shisa groups add`.",
            "Quote a group name that contains spaces or shell symbols. If a name starts with a hyphen, use `shisa groups add -- GROUP PATH` or pass the name with `--group=GROUP` to commands that take that option.",
            "A group can be marked to unlock together (`shisa groups set GROUP --unlock-together`). Then one approval of a file in the group also unlocks the other active files of the group: the Touch ID prompt on open, `shisa approve` and `shisa run`. The Shisa dialog lists the requested files and the other files that unlock with them. Only the marked groups of the file itself count; the other groups of those files do not.",
            "Each change to a group asks for Touch ID first: `shisa groups add`, `shisa groups remove`, `shisa groups delete`, `shisa groups set`, `shisa protect` of a file or a folder, a new file of a watched folder, and `shisa undelete`. A refused prompt changes nothing. A request that changes nothing asks for nothing.",
        ],
        changes: "see each subcommand.",
        examples: [
            Example(command: "shisa groups add aws ~/.aws/config ~/.aws/credentials", result: "Put two protected files in the group aws."),
            Example(command: "shisa groups set aws --unlock-together", result: "Mark the group aws: one approval unlocks all its files."),
            Example(command: "shisa groups list", result: "Show each group, its number of files and its mark."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "groups",
        abstract: "Manage groups of protected files and set which groups unlock together.",
        discussion: doc.discussion,
        subcommands: [GroupListCommand.self, GroupAddCommand.self, GroupRemoveCommand.self, GroupSetCommand.self, GroupDeleteCommand.self]
    )
}

struct GroupAddCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "Each PATH must be a protected file. A file that is already in the group stays as it is.",
            "A file in a group unlocks with the other files of the group when the group is marked to unlock together, now or later. So Shisa asks for Touch ID before it adds a file, also when the group is not marked. The Shisa dialog lists the files and the group. A refused prompt changes nothing. When all files are already in the group, there is no prompt.",
        ],
        changes: "puts the files in the group.",
        person: PersonStep(action: "Approve with Touch ID when a file is not in the group yet.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa groups add aws ~/.aws/config ~/.aws/credentials", result: "Put two protected files in the group aws."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Put protected files in a group.",
        discussion: doc.discussion
    )

    @Argument(help: "The group name.") var group: String
    @Argument(help: "The protected files to put in the group.") var paths: [String]

    func validate() throws {
        try GroupText.validate([group])
        guard !paths.isEmpty else { throw ValidationError("name at least one protected file") }
    }

    func run(using client: VaultClient) throws {
        try client.addToGroup(group, paths.map(client.url)).lines.forEach(Console.out)
    }
}

struct GroupRemoveCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "Each PATH must be a protected file. The files stay protected. The group's mark stays, also when the group has no files left.",
            "Shisa asks for Touch ID before it takes a file out of the group. The Shisa dialog lists the files and the group. A refused prompt changes nothing. When none of the files is in the group, there is no prompt.",
        ],
        changes: "takes the files out of the group.",
        person: PersonStep(action: "Approve with Touch ID when a file is in the group.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa groups remove aws ~/.aws/config", result: "Take ~/.aws/config out of the group aws."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Take protected files out of a group.",
        discussion: doc.discussion
    )

    @Argument(help: "The group name.") var group: String
    @Argument(help: "The protected files to take out of the group.") var paths: [String]

    func validate() throws {
        try GroupText.validate([group])
        guard !paths.isEmpty else { throw ValidationError("name at least one protected file") }
    }

    func run(using client: VaultClient) throws {
        try client.removeFromGroup(group, paths.map(client.url)).lines.forEach(Console.out)
    }
}

struct GroupDeleteCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["Touch ID confirms the deletion. Files stay protected and folders stay watched."],
        changes: "Removes the group from all files and watched folders and clears its settings.",
        examples: [Example(command: "shisa groups delete aws", result: "Delete the group aws.")],
        exits: Standard.daemonExits + [.denied])

    static let configuration = CommandConfiguration(
        commandName: "delete", abstract: "Delete a group and keep its files protected.", discussion: doc.discussion
    )

    @Argument(help: "The group name.") var group: String

    func validate() throws {
        try GroupText.validate([group])
    }

    func run(using client: VaultClient) throws {
        try client.deleteGroup(group).lines.forEach(Console.out)
    }
}

struct GroupSetCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "With --unlock-together, one approval of a file in the group also unlocks the other active files of the group. The group needs no files yet.",
            "Shisa asks for Touch ID before it sets or removes the mark, for any number of files in the group (also none). A refused prompt changes nothing. When the mark is already as you ask, there is no prompt.",
            "AI agents: mark a group only when the person asks for it.",
        ],
        changes: "sets or removes the group's mark.",
        person: PersonStep(action: "Approve with Touch ID when the mark changes.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa groups set aws --unlock-together", result: "Mark the group aws: one approval unlocks all its files."),
            Example(command: "shisa groups set aws --no-unlock-together", result: "Remove the mark: each file asks for its own approval again."),
        ],
        exits: Standard.daemonExits + [.denied])

    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Mark a group so that its files unlock together, or remove the mark.",
        discussion: doc.discussion
    )

    @Argument(help: "The group name.") var group: String
    @Flag(inversion: .prefixedNo, help: "Unlock all files of the group with one approval.") var unlockTogether: Bool

    func validate() throws {
        try GroupText.validate([group])
    }

    func run(using client: VaultClient) throws {
        try client.setGroup(group, unlockTogether: unlockTogether).lines.forEach(Console.out)
    }
}

struct GroupListCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["FILES counts the active files of the group. A group shows when a file or a watched folder has it, or when it has a mark."],
        changes: "nothing. It only reads.",
        json: "`\(GroupListOutput.schema)`",
        examples: [
            Example(command: "shisa groups list", result: "Show a table: GROUP, FILES, UNLOCK TOGETHER."),
            Example(command: "shisa groups list --json", result: "Print every group with its mark and its number of files."),
        ],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the groups with their number of files and their mark.",
        discussion: doc.discussion
    )

    @Flag(help: "Print JSON (\(GroupListOutput.schema)) instead of the table.") var json = false

    func run(using client: VaultClient) throws {
        let result = try client.groups()
        if json {
            Console.out(JSONOutput.text(GroupListOutput(groups: result.value)))
            return
        }
        result.lines.forEach(Console.out)
    }
}
