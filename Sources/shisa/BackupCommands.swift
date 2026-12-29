import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

struct BackupCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: ["Use the recovery key to read file contents from either backup format. Entire backups also require the backup passphrase."],
        changes: "see each subcommand.",
        daemon: .optional("required for backup management. Restore works offline."),
        examples: [
            Example(command: "shisa backup status", result: "Show the backup settings and the newest backup in the folder."),
            Example(command: "shisa backup restore saved.sqlite --output recovered", result: "Extract the files from a backup."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound, .conflict, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "backup",
        abstract: "Manage automatic vault backups and restore files from a backup.",
        discussion: doc.discussion,
        subcommands: [BackupEnableCommand.self, BackupStatusCommand.self, BackupNowCommand.self, BackupListCommand.self,
                      BackupDisableCommand.self, BackupRestoreCommand.self]
    )
}

struct BackupEnableCommand: VaultCommand {
    enum Protection: String, ExpressibleByArgument, CaseIterable {
        case contents
        case entire
    }

    static let doc = CommandDoc(
        details: [
            "With contents protection, file contents stay encrypted. Names, paths, groups, and timestamps remain readable. To recover the files, enter the vault recovery key.",
            "With entire protection, the backup passphrase also protects the metadata inside each backup. The backup filename, size, and date remain visible. To recover the files, enter the backup passphrase and the vault recovery key.",
            "Run enable again to change the settings. Keep the passphrase for each backup you want to recover.",
        ],
        changes: "sets the backup destination and protection, turns on automatic backups, and saves a backup now.",
        person: PersonStep(action: "Approve with Touch ID. For entire protection, enter the backup passphrase twice in a terminal.", enforcedBy: "Touch ID and the hidden passphrase prompt"),
        examples: [
            Example(command: "shisa backup enable --destination ~/Backups --protection contents", result: "Back up to an existing folder with encrypted contents."),
            Example(command: "shisa backup enable --destination ~/Backups --protection entire", result: "Back up to an existing folder with encrypted contents and metadata."),
        ],
        exits: Standard.daemonExits + [.denied, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Turn on automatic backups and save a backup now.",
        discussion: doc.discussion
    )

    @Option(help: ArgumentHelp("An existing folder for backups.", valueName: "path")) var destination: String
    @Option(help: "Protect file contents with contents or protect the entire backup with entire.") var protection: Protection

    func run(using client: VaultClient) throws {
        let encryption = try protection == .entire ? Self.makeEncryption() : nil
        let destinationPath = client.url(destination).path(percentEncoded: false)
        try BackupText.printSaved(client.backup(.enable(destination: destinationPath, encryption: encryption)))
    }

    private static func makeEncryption() throws -> BackupEncryption {
        let passphrase = try SecretPrompt.backupPassphrase()
        let confirmation = try SecretPrompt.backupPassphrase(confirmation: true)
        guard passphrase == confirmation else { throw ClientError.usage("the backup passphrases do not match") }
        do {
            return try BackupEncryption.create(passphrase: passphrase)
        } catch {
            throw ClientError.failure(error.localizedDescription)
        }
    }
}

struct BackupStatusCommand: VaultCommand {
    static let doc = CommandDoc(
        changes: "nothing. It reads the settings and the backup folder.",
        examples: [Example(command: "shisa backup status", result: "Show the backup settings and the newest backup in the folder.")],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the backup destination, protection, and newest backup.",
        discussion: doc.discussion
    )

    func run(using client: VaultClient) throws {
        let report = try client.backup(.status)
        guard let destination = report.destination else {
            Console.out("Automatic backups are off.")
            return
        }
        Console.out("Destination: \(destination)")
        Console.out("Protection: \(report.encrypted ? "Entire backup" : "File contents only")")
        if let newest = report.files.first {
            Console.out("Newest backup in this folder: \(BackupText.describe(newest))")
            Console.out(BackupText.uploadReminder)
        } else {
            Console.out("No backups found in this folder.")
        }
        if let failure = report.failure { Console.error("shisa: \(failure)") }
    }
}

struct BackupNowCommand: VaultCommand {
    static let doc = CommandDoc(
        changes: "saves a backup to the configured folder.",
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

    static func describe(_ path: String) -> String {
        let url = URL(filePath: path)
        let date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return date.map { "\($0.formatted(.iso8601))  \(path)" } ?? path
    }

    static func printSaved(_ report: BackupReport) throws {
        if let failure = report.failure { throw ClientError.failure(failure) }
        guard let path = report.files.first else { throw ClientError.failure("no new backup found") }
        Console.out("Saved backup to \(path)")
        Console.out(uploadReminder)
    }
}
