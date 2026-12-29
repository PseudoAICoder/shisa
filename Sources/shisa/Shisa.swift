import ArgumentParser
import Darwin
import Foundation

struct Shisa: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shisa",
        abstract: "A credential vault for macOS.",
        discussion: """
            Shisa keeps credential files encrypted at their normal paths. A program that opens one gets it after a Touch ID \
            approval.

            For agents and scripts: `shisa reference` prints every command, the exit codes, the error kinds and the JSON \
            shapes. `list`, `status`, `groups list`, `doctor`, `log`, `events` and `skill` take --json. Each error kind has its own exit code.
            """,
        groupedSubcommands: [
            CommandGroup(name: "Common commands", subcommands: [
                ListCommand.self, ProtectCommand.self, UnprotectCommand.self, UpdateCommand.self,
                ApproveCommand.self, RunCommand.self, LockCommand.self,
            ]),
            CommandGroup(name: "Management", subcommands: [
                GroupsCommand.self, DeleteCommand.self, UndeleteCommand.self, PurgeCommand.self,
            ]),
            CommandGroup(name: "Status and activity", subcommands: [StatusCommand.self, LogCommand.self, EventsCommand.self, DoctorCommand.self]),
            CommandGroup(name: "Maintenance", subcommands: [
                InitCommand.self, ReloadCommand.self, BackupCommand.self, RecoverCommand.self, UpgradeCommand.self, UninstallCommand.self,
            ]),
            CommandGroup(name: "Tools", subcommands: [SkillCommand.self, ReferenceCommand.self, MascotCommand.self]),
        ]
    )
}

enum HelpText {
    static func forStandardOutput(_ text: String) -> String {
        let environment = ProcessInfo.processInfo.environment
        let useColor = isatty(STDOUT_FILENO) == 1
            && environment["TERM"] != "dumb"
            && environment["NO_COLOR", default: ""].isEmpty
        return render(text, useColor: useColor)
    }

    static func render(_ text: String, useColor: Bool) -> String {
        guard text.hasPrefix("OVERVIEW: ") || text.hasPrefix("USAGE: ") else { return text }
        let groupTitles = Dictionary(uniqueKeysWithValues: Shisa.configuration.groupedSubcommands.map {
            ("\($0.name.uppercased()) SUBCOMMANDS:", "\($0.name):")
        })
        return text.components(separatedBy: "\n\n").map { section in
            let lines = section.split(separator: "\n", omittingEmptySubsequences: false)
            guard let header = lines.first.map(String.init),
                  header == "SUBCOMMANDS:" || groupTitles[header] != nil else { return section }
            let rows = useColor ? lines.dropFirst().map(colorCommandRow) : lines.dropFirst().map(String.init)
            return ([groupTitles[header] ?? header] + rows).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private static func colorCommandRow(_ line: Substring) -> String {
        let labelAndDescription = line.dropFirst(2)
        guard line.hasPrefix("  "), labelAndDescription.first?.isWhitespace == false else { return String(line) }
        let endOfLabel = labelAndDescription.range(of: "  ")?.lowerBound ?? line.endIndex
        return "  \u{001B}[36m\(labelAndDescription[..<endOfLabel])\u{001B}[39m\(line[endOfLabel...])"
    }
}
