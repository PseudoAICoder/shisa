import Foundation
import ShisaCore

public enum FileText {
    public static func protectLines(_ file: ProtectedFile, path: String, groups: [String]) -> [String] {
        let entry = file.entry
        let size = Format.bytes(entry.file.size)
        var lines: [String] = switch file.kind {
        case .new:
            ["Protected \(path) (\(size)) as file \(entry.file.id). The original was overwritten and removed."]
        case .reimported:
            ["Re-imported \(path) (\(size)) as an update of its protected copy. The plain file was overwritten and replaced by the link."]
        case .undeleted:
            ["Undeleted file \(entry.file.id) and protected \(path) (\(size)) as its new content. The content from before the delete is kept as an old version. The plain file was overwritten and replaced by the link."]
        }
        if file.kind != .new && !groups.isEmpty {
            lines.append("The groups of the file did not change. To put it in a group, run `shisa group add GROUP \(ShellText.pathWord(path) ?? "PATH")`.")
        }
        lines.append("Old copies may still exist in backups; consider rotating this credential.")
        return lines
    }
}

/// What the person must see before a purge.
public enum PurgeText {
    public static func fileLines(_ entries: [FileEntry]) -> [String] {
        ["These deleted files and their encrypted copies will be removed for good:"]
            + entries.map { "  \($0.file.id)  \($0.displayPath)" }
    }

    public static func versionLines(_ items: [ListItem]) -> [String] {
        ["The old versions of these files will be removed for good. The files stay:"]
            + items.map { "  \($0.entry.file.id)  \($0.entry.displayPath)  \($0.versions.count) old" }
    }
}

public enum InitText {
    public static let replaceKeysWarning = """
        This deletes the device key and the keychain items of the earlier vault and makes new ones.
        Files sealed to the old device key then open only with the old recovery key (`shisa recover`).
        """

    public static let nextSteps = [
        "The daemon now serves the vault; run `shisa doctor` to check the install.",
        "To teach your AI agents to use Shisa, run `shisa skill setup`.",
    ]
}

public enum UninstallText {
    /// The administrator step that finishes an uninstall, as the CLI prints it.
    public static func rootStepLines(layout: InstallLayout = InstallLayout()) -> [String] {
        ["To remove the app, its launcher in the Applications folder, the command and manual links, the install log, the pkg receipt, the update rule and the settings of the app, run as an admin:",
         "  \(layout.rootRemovalCommand)"]
    }

    public static func vaultStaysLine(paths: VaultPaths) -> String {
        "The vault was left in place: \(paths.tildePath(paths.databaseFile)) and its keychain items. "
            + "The audit log was left in \(paths.tildePath(paths.logDirectory)). "
            + "Delete the folders \(paths.tildePath(paths.supportDirectory)) and \(paths.tildePath(paths.logDirectory)) yourself when you no longer need them."
    }
}
