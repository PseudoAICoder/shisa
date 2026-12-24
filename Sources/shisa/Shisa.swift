import ArgumentParser

struct Shisa: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shisa",
        abstract: "A credential vault for macOS.",
        discussion: """
            Shisa keeps credential files encrypted at their normal paths. A program that opens one gets it after a Touch ID \
            approval.

            For agents and scripts: `shisa reference` prints every command, the exit codes, the error kinds and the JSON \
            shapes. `list`, `status`, `group list`, `doctor`, `log`, `events` and `skill` take --json. Each error kind has its own exit code.
            """,
        subcommands: [
            InitCommand.self, MascotCommand.self, ProtectCommand.self, UpdateCommand.self, UnprotectCommand.self, DeleteCommand.self,
            UndeleteCommand.self, PurgeCommand.self, ListCommand.self, GroupCommand.self,
            StatusCommand.self, ApproveCommand.self, RunCommand.self, LockCommand.self, ReloadCommand.self, LogCommand.self, EventsCommand.self,
            DoctorCommand.self, RecoverCommand.self, UpgradeCommand.self, UninstallCommand.self, SkillCommand.self, ReferenceCommand.self,
        ]
    )
}
