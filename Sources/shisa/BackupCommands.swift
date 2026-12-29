import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

struct BackupCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: ["New backups encrypt file contents and vault metadata. Use the vault recovery key to restore files."],
        changes: "see each subcommand.",
        daemon: .optional("required for backup management. Restore works offline."),
        examples: [
            Example(command: "shisa backup status", result: "Show the backup settings and the newest backup in the folder."),
            Example(command: "shisa backup restore saved.shisabackup --output recovered", result: "Extract the files from a backup."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound, .conflict, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "backup",
        abstract: "Manage automatic vault backups and restore files from a backup.",
        discussion: doc.discussion,
        subcommands: [BackupEnableCommand.self, BackupConfigureCommand.self, BackupStatusCommand.self, BackupNowCommand.self,
                      BackupListCommand.self, BackupDisableCommand.self, BackupRestoreCommand.self]
    )
}

struct BackupEnableCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "Backups encrypt file contents and vault metadata. The file name contains the date and a vault identifier. The file size is visible.",
            "Keep your vault recovery key. Use --verify-key to check that your saved recovery key matches this vault.",
            "Give an existing folder as the destination. Shisa creates backup files inside this folder.",
            "The default policy checks every 24 hours and keeps the newest 14 backups. Unchanged vault versions are skipped.",
        ],
        changes: "sets the backup destination, turns on automatic backups, and saves a backup now.",
        person: PersonStep(action: "Approve with Touch ID. With --verify-key, enter the vault recovery key yourself.", enforcedBy: "Touch ID and an optional hidden terminal prompt"),
        examples: [
            Example(command: "shisa backup enable --destination ~/Backups", result: "Back up to an existing folder."),
            Example(command: "shisa backup enable --destination ~/Backups --verify-key", result: "Check your recovery key and turn on automatic backups."),
            Example(command: "shisa backup enable --destination ~/Backups --interval-hours 12 --keep 30", result: "Check every 12 hours and keep the newest 30 backups."),
        ],
        exits: Standard.daemonExits + [.denied, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Turn on automatic backups and save a backup now.",
        discussion: doc.discussion
    )

    @Option(help: ArgumentHelp("An existing folder for backups.", valueName: "path")) var destination: String
    @Flag(help: "Check your saved recovery key at a hidden terminal prompt.") var verifyKey = false
    @Option(help: "Hours between automatic backup checks, from 1 to 48.") var intervalHours = 24
    @Option(help: "Number of newest backups to keep, from 1 to 30.") var keep = 14

    var policy: BackupPolicy { BackupPolicy(intervalHours: intervalHours, retentionCount: keep) }

    func validate() throws {
        try BackupText.validate(policy)
    }

    func run(using client: VaultClient) throws {
        let verification = try verifyKey ? SecretPrompt.recoveryKey().publicKeys : nil
        let destinationPath = client.url(destination).path(percentEncoded: false)
        try BackupText.printSaved(client.backup(.enable(destination: destinationPath, verification: verification, policy: policy)))
    }
}

struct BackupConfigureCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["Unchanged vault versions are skipped, including with `shisa backup now`."],
        changes: "sets the interval and copy limit. A lower limit removes older managed backups in this folder.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [Example(command: "shisa backup configure --interval-hours 12 --keep 30", result: "Check every 12 hours and keep the newest 30 backups.")],
        exits: Standard.daemonExits + [.denied])

    static let configuration = CommandConfiguration(
        commandName: "configure",
        abstract: "Change the automatic backup policy.",
        discussion: doc.discussion
    )

    @Option(help: "Hours between automatic backup checks, from 1 to 48.") var intervalHours: Int
    @Option(help: "Number of newest backups to keep, from 1 to 30.") var keep: Int

    var policy: BackupPolicy { BackupPolicy(intervalHours: intervalHours, retentionCount: keep) }

    func validate() throws {
        try BackupText.validate(policy)
    }

    func run(using client: VaultClient) throws {
        let report = try client.backup(.configure(policy: policy))
        if let failure = report.failure { throw ClientError.failure(failure) }
        BackupText.printPolicy(report.policy)
    }
}

struct BackupStatusCommand: VaultCommand {
    static let doc = CommandDoc(
        changes: "nothing. It reads the settings and the backup folder.",
        examples: [Example(command: "shisa backup status", result: "Show the backup settings and the newest backup in the folder.")],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the backup destination, policy, protection, and newest backup.",
        discussion: doc.discussion
    )

    func run(using client: VaultClient) throws {
        let report = try client.backup(.status)
        guard let destination = report.destination else {
            if let failure = report.failure { throw ClientError.failure(failure) }
            Console.out("Automatic backups are off.")
            return
        }
        BackupText.printPolicy(report.policy)
        Console.out("Destination: \(destination)")
        if let newest = report.files.first {
            Console.out("Newest backup in this folder: \(BackupText.describe(newest))")
            Console.out(BackupUpload.check(URL(filePath: newest))?.rawValue ?? BackupText.uploadReminder)
        } else {
            Console.out("No backups found in this folder.")
        }
        if let failure = report.failure { Console.error("shisa: \(failure)") }
    }
}

struct BackupNowCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["If the latest copy matches the vault version, no new backup is saved."],
        changes: "saves a changed vault version to the configured folder.",
        examples: [Example(command: "shisa backup now", result: "Save a new backup now.")],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "now",
        abstract: "Save a backup now.",
        discussion: doc.discussion
    )

    func run(using client: VaultClient) throws {
        try BackupText.printSaved(client.backup(.now))
    }
}

struct BackupListCommand: VaultCommand {
    static let doc = CommandDoc(
        changes: "nothing. It reads the backup folder.",
        examples: [Example(command: "shisa backup list", result: "List the backups in the configured folder, newest first.")],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List backups in the configured folder, newest first.",
        discussion: doc.discussion
    )

    func run(using client: VaultClient) throws {
        let report = try client.backup(.list)
        if let failure = report.failure, report.files.isEmpty { throw ClientError.failure(failure) }
        if report.destination == nil {
            Console.out("Automatic backups are off.")
        } else if report.files.isEmpty {
            Console.out("No backups found in this folder.")
        } else {
            report.files.map(BackupText.describe).forEach(Console.out)
        }
        if let failure = report.failure { Console.error("shisa: \(failure)") }
    }
}

struct BackupDisableCommand: VaultCommand {
    static let doc = CommandDoc(
        changes: "turns off automatic backups and keeps the backup files.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [Example(command: "shisa backup disable", result: "Stop automatic backups.")],
        exits: Standard.daemonExits + [.denied])

    static let configuration = CommandConfiguration(
        commandName: "disable",
        abstract: "Turn off automatic backups.",
        discussion: doc.discussion
    )

    func run(using client: VaultClient) throws {
        let report = try client.backup(.disable)
        if let failure = report.failure { throw ClientError.failure(failure) }
        Console.out("Automatic backups are off. Existing backups remain in their folder.")
    }
}

private enum BackupText {
    static let uploadReminder = "For iCloud Drive, check upload in Finder."

    static func validate(_ policy: BackupPolicy) throws {
        guard policy.isValid else { throw ValidationError("--interval-hours must be from 1 to 48; --keep must be from 1 to 30") }
    }

    static func printPolicy(_ policy: BackupPolicy) {
        Console.out("Backup interval: \(policy.intervalHours) hours")
        Console.out("Backups to keep: \(policy.retentionCount)")
    }

    static func describe(_ path: String) -> String {
        let url = URL(filePath: path)
        let date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return date.map { "\($0.formatted(.iso8601))  \(path)" } ?? path
    }

    static func printSaved(_ report: BackupReport) throws {
        if let failure = report.failure { throw ClientError.failure(failure) }
        if report.skipped {
            Console.out("No new backup saved. The vault version has not changed.")
            return
        }
        guard let path = report.files.first else { throw ClientError.failure("no new backup found") }
        Console.out("Saved backup to \(path)")
        Console.out(BackupUpload.check(URL(filePath: path))?.rawValue ?? uploadReminder)
    }
}
