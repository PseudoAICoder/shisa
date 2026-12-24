import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

struct Example: Equatable {
    var command: String
    var result: String
}

enum DaemonUse: Equatable {
    case required
    case notUsed
    case optional(String)
}

struct PersonStep: Equatable {
    var action: String
    var enforcedBy: String?

    var text: String {
        action + " " + (enforcedBy.map { "Shisa enforces this with \($0)." }
            ?? "Shisa does not enforce this: an agent must ask the person first.")
    }
}

enum CommandClass: String, CaseIterable {
    case core
    case platform

    var meaning: String {
        switch self {
        case .core: "The same on each platform that has Shisa: the options, the exit codes and the JSON output."
        case .platform: "Belongs to the install on this platform. Another platform can have other commands for it."
        }
    }
}

struct CommandDoc {
    var commandClass: CommandClass = .core
    var details: [String] = []
    var changes: String
    var person: PersonStep?
    var daemon: DaemonUse = .required
    var json: String?
    var examples: [Example]
    var exits: [ErrorKind]
    var exitNote: String?

    var discussion: String {
        var parts = details
        parts.append("Changes: \(changes)")
        parts.append("Needs a person: \(person?.text ?? "no.")")
        switch daemon {
        case .required: parts.append("Daemon: required.")
        case .notUsed: parts.append("Daemon: not used.")
        case .optional(let text): parts.append("Daemon: \(text)")
        }
        if let json { parts.append("JSON: --json prints \(json) (see `shisa reference`).") }
        let lines = examples.map { "  $ \($0.command)\n      \($0.result)" }
        parts.append("Examples:\n" + lines.joined(separator: "\n"))
        let codes = ["0 success"] + exits.map { "\($0.exitCode) \($0.rawValue)" }
        parts.append("Exit codes: " + codes.joined(separator: ", ") + "." + (exitNote.map { " " + $0 } ?? ""))
        return CLIInvocation.render(parts.joined(separator: "\n\n"), command: CLIInvocation.command)
    }
}

enum CLIInvocation {
    static var command: String {
        guard Bundle.main.object(forInfoDictionaryKey: "ShisaTeamIdentifier") != nil else {
            return "shisa"
        }
        return URL(filePath: InstallLayout().cliLink).lastPathComponent
    }

    static func render(_ text: String, command: String) -> String {
        text.replacingOccurrences(of: #"(?<![A-Za-z0-9_./-])shisa(?=[\s`]|$)"#, with: command, options: .regularExpression)
    }
}

protocol DocumentedCommand: ParsableCommand {
    static var doc: CommandDoc { get }
}

protocol VaultCommand: DocumentedCommand {
    func run(using client: VaultClient) throws
}

extension VaultCommand {
    func run() throws {
        try run(using: VaultClient())
    }
}

enum Standard {
    static let daemonExits: [ErrorKind] = [.failure, .usage, .daemonUnavailable]
}

struct ReferenceCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: ["The reference lists every command with its help, the exit codes and error kinds, the JSON shapes, and the steps that need a person."],
        changes: "nothing. It only prints.",
        daemon: .notUsed,
        examples: [
            Example(command: "shisa reference", result: "Print the full reference in Markdown."),
            Example(command: "shisa --experimental-dump-help", result: "Print every command, option and argument as one JSON tree."),
        ],
        exits: [.usage])

    static let configuration = CommandConfiguration(
        commandName: "reference",
        abstract: "Print the full CLI reference in Markdown: every command, the exit codes and the JSON output shapes.",
        discussion: doc.discussion
    )

    func run() throws {
        FileHandle.standardOutput.write(Data(CLIReference.markdown().utf8))
    }
}

enum CLIReference {
    static var commands: [any DocumentedCommand.Type] {
        allCommands.compactMap { $0 as? any DocumentedCommand.Type }
    }

    static var allCommands: [any ParsableCommand.Type] {
        tree(Shisa.configuration.subcommands, prefix: []).map(\.command)
    }

    static func tree(_ list: [any ParsableCommand.Type], prefix: [String]) -> [(path: [String], command: any ParsableCommand.Type)] {
        list.flatMap { command in
            let path = prefix + [command.configuration.commandName ?? String(describing: command)]
            return [(path, command)] + tree(command.configuration.subcommands, prefix: path)
        }
    }

    static func markdown(command: String = CLIInvocation.command) -> String {
        var out: [String] = []
        out.append("# shisa command reference")
        out.append("")
        out.append(Shisa.configuration.abstract)
        out.append("")
        out.append("## For agents")
        out.append("")
        out.append("- Explore: `shisa reference` prints this page. `shisa help COMMAND` prints one command. `man shisa` shows the manual page "
            + "that the pkg installs. `shisa --experimental-dump-help` prints every command, option and argument as JSON.")
        out.append("- Read state as JSON: \(JSONOutput.shapes.filter { $0.schema.hasPrefix("shisa.") && $0.schema != ErrorOutput.schema }.map { "`\($0.command)`" }.joined(separator: ", ")), `shisa log --json`, `shisa events --json`.")
        out.append("- Check the exit code first. Each error kind has its own code (table below). With `--json`, standard error also has a `\(ErrorOutput.schema)` object.")
        out.append("- Start with `shisa doctor --json` when a command exits with 3 (`daemon_unavailable`).")
        out.append("- Commands print text for people. Parse only `--json` output: the text can change in any version.")
        out.append("")
        out.append("### Command classes")
        out.append("")
        out.append("| Class | Meaning | Commands |")
        out.append("| --- | --- | --- |")
        for commandClass in CommandClass.allCases {
            let names = commands.filter { $0.doc.commandClass == commandClass }.map { "`\(name(of: $0))`" }
            out.append("| \(commandClass.rawValue) | \(cell(commandClass.meaning)) | \(names.joined(separator: ", ")) |")
        }
        out.append("")
        out.append("`doctor` is a core command, but its check group `platform` belongs to the install on this platform. Only the group `vault` is the same on each platform.")
        out.append("")
        out.append("### Commands that need a person")
        out.append("")
        out.append("Do not run these for the person without asking. Tell them what will happen, and let them run it or approve it. "
            + "Shisa enforces only the steps with an entry in the last column. The other steps are rules for agents: "
            + "a program of this user can run those commands with no prompt.")
        out.append("")
        out.append("| Command | What the person must do | Enforced by |")
        out.append("| --- | --- | --- |")
        for command in commands {
            guard let person = command.doc.person else { continue }
            out.append("| `shisa \(name(of: command))` | \(cell(person.action)) | \(person.enforcedBy ?? "nothing") |")
        }
        out.append("")
        out.append("### Safe order")
        out.append("")
        out.append("1. `shisa doctor --json`: fix every failed check before the other commands.")
        out.append("2. `shisa status --json` and `shisa list --json`: see what is stored and what is readable now.")
        out.append("3. `shisa run -g GROUP -- COMMAND`: give a command its files for as long as it runs. Prefer it to `shisa approve`, which keeps files readable until the time is up.")
        out.append("4. `shisa lock`: end every approval when the work is done.")
        out.append("")
        out.append("## Exit codes")
        out.append("")
        out.append("| Code | Kind | Meaning |")
        out.append("| --- | --- | --- |")
        out.append("| 0 | success | The command did what it says. |")
        for kind in ErrorKind.allCases {
            out.append("| \(kind.exitCode) | `\(kind.rawValue)` | \(cell(kind.meaning)) |")
        }
        out.append("")
        out.append("`shisa run` exits with the status of its command when the command ran: 128 + N when a signal N stopped it, "
            + "126 when the command cannot be run, 127 when it is not found. "
            + "Before the command starts, `shisa run` uses the codes above, so a code can come from either. "
            + "Use `shisa run --json`: a `\(ErrorOutput.schema)` line on standard error means the code is shisa's.")
        out.append("")
        out.append("## JSON output")
        out.append("")
        out.append("Dates are ISO 8601 in UTC. Keys are sorted. A key whose value is not known is null, not left out. "
            + "A new schema version (`/2`) comes only with a change that removes or changes a field; new fields can come in the same version.")
        for shape in JSONOutput.shapes {
            out.append("")
            out.append("### `\(shape.schema)`")
            out.append("")
            out.append("From `\(shape.command)`. \(shape.summary)")
            out.append("")
            out.append("| Field | Type | Meaning |")
            out.append("| --- | --- | --- |")
            for field in shape.fields {
                out.append("| `\(field.name)` | \(field.type) | \(cell(field.meaning)) |")
            }
        }
        out.append("")
        out.append("## Commands")
        for command in commands {
            out.append("")
            out.append("### shisa \(name(of: command))")
            out.append("")
            out.append(command.configuration.abstract)
            out.append("")
            out.append("Class: \(command.doc.commandClass.rawValue).")
            out.append("")
            out.append("```text")
            out.append(Shisa.helpMessage(for: command, columns: 100).trimmingCharacters(in: .whitespacesAndNewlines))
            out.append("```")
        }
        return CLIInvocation.render(out.joined(separator: "\n") + "\n", command: command)
    }

    static func name(of command: any ParsableCommand.Type) -> String {
        let path = tree(Shisa.configuration.subcommands, prefix: []).first { ObjectIdentifier($0.command) == ObjectIdentifier(command) }?.path
        return path?.joined(separator: " ") ?? command.configuration.commandName ?? String(describing: command)
    }

    static func cell(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }
}
