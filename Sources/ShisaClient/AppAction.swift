import Foundation
import ShisaCore

/// A CLI command with places for the values of one row, such as `shisa approve PATH --for TIME`.
public struct CLICommand: Equatable, Sendable {
    public enum Place: String, CaseIterable, Sendable {
        case path = "PATH"
        case folder = "FOLDER"
        case file = "FILE"
        case group = "GROUP"
        case time = "TIME"
        case result = "RESULT"
        case id = "ID"
    }

    public enum Argument: Equatable, Sendable {
        case flag(String)
        case value(Place)
        case option(String, Place)
        /// An option that is left out when it has no value.
        case optional(String, Place)
    }

    public let path: [String]
    public let arguments: [Argument]

    init(_ path: String..., arguments: [Argument] = []) {
        self.path = path
        self.arguments = arguments
    }

    /// The command as the documentation shows it.
    public var usage: String {
        (["shisa"] + path + arguments.map { argument in
            switch argument {
            case .flag(let name): name
            case .value(let place): place.rawValue
            case .option(let name, let place): "\(name) \(place.rawValue)"
            case .optional(let name, let place): "[\(name) \(place.rawValue)]"
            }
        }).joined(separator: " ")
    }

    /// The words after `shisa`, with `values` in their places, or nil when a place has no value. A place with more than
    /// one value repeats its argument.
    public func words(_ values: [Place: [String]]) -> [String]? {
        words(values, quote: { text, _ in text })
    }

    /// The command as one line for a shell, or nil when a place has no value or a path is not safe in a command.
    public func line(_ values: [Place: [String]], layout: InstallLayout = InstallLayout()) -> String? {
        let program = URL(filePath: layout.cliLink).lastPathComponent
        let words = words(values) { text, place in
            if place == .group { return ShellText.groupWord(text) }
            guard text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return switch place {
            case .path, .folder, .file: ShellText.pathWord(text)
            case .group, .time, .result, .id: ShellText.word(text)
            }
        }
        return words.map { ([program] + $0).joined(separator: " ") }
    }

    private func words(_ values: [Place: [String]], quote: (String, Place) -> String?) -> [String]? {
        var words = path
        var afterTerminator: [String] = []
        for argument in arguments {
            let name: String?
            let place: Place
            switch argument {
            case .flag(let flag):
                words.append(flag)
                continue
            case .value(let wanted): (name, place) = (nil, wanted)
            case .option(let option, let wanted): (name, place) = (option, wanted)
            case .optional(let option, let wanted):
                guard values[wanted]?.isEmpty == false else { continue }
                (name, place) = (option, wanted)
            }
            guard let given = values[place], !given.isEmpty else { return nil }
            for text in given {
                guard let word = quote(text, place) else { return nil }
                if place == .group, text.hasPrefix("-") {
                    if let name {
                        words.append("\(name)=\(word)")
                    } else {
                        afterTerminator.append(word)
                    }
                } else if name == nil, !afterTerminator.isEmpty {
                    afterTerminator.append(word)
                } else {
                    words += [name, word].compactMap { $0 }
                }
            }
        }
        return afterTerminator.isEmpty ? words : words + ["--"] + afterTerminator
    }
}

/// Each action of the Mac app. An action that uses a function of Shisa names its CLI command, because the app has no
/// function that the CLI does not have. An action with no command only shows something or uses a function of macOS.
public enum AppAction: String, CaseIterable, Sendable {
    case showState = "show_state"
    case showGrants = "show_grants"
    case lockNow = "lock_now"
    case openWindow = "open_window"
    case finishSetup = "finish_setup"
    case checkForUpdates = "check_for_updates"
    case quit
    case chooseMenuBarIcon = "choose_menu_bar_icon"

    case runChecks = "run_checks"
    case openSettingsPane = "open_settings_pane"
    case showActivity = "show_activity"
    case showAbout = "show_about"
    case uninstall

    case allowBackgroundItems = "allow_background_items"
    case turnOnFileSystem = "turn_on_file_system"
    case allowNotifications = "allow_notifications"
    case createVault = "create_vault"
    case createVaultAgain = "create_vault_again"
    case checkAgain = "check_again"

    case showFiles = "show_files"
    case protectFile = "protect_file"
    case protectFolder = "protect_folder"
    case approveFile = "approve_file"
    case replaceContent = "replace_content"
    case editGroups = "edit_groups"
    case addToGroup = "add_to_group"
    case removeFromGroup = "remove_from_group"
    case unprotectFile = "unprotect_file"
    case deleteFile = "delete_file"
    case unprotectFolder = "unprotect_folder"
    case restoreFile = "restore_file"
    case purgeFile = "purge_file"
    case purgeOldVersions = "purge_old_versions"
    case revealInFinder = "reveal_in_finder"
    case copyCLICommand = "copy_cli_command"

    case deleteGroup = "delete_group"
    case showGroups = "show_groups"
    case unlockGroupTogether = "unlock_group_together"
    case unlockGroupSeparately = "unlock_group_separately"
    case approveGroup = "approve_group"

    public var command: CLICommand? {
        switch self {
        case .showState, .showGrants: CLICommand("status")
        case .lockNow: CLICommand("lock")
        case .runChecks, .checkAgain: CLICommand("doctor")
        case .showActivity: CLICommand("log", arguments: [.optional("--file", .path), .optional("--result", .result)])
        case .uninstall: CLICommand("uninstall")
        case .createVault: CLICommand("init")
        case .createVaultAgain: CLICommand("init", arguments: [.flag("--replace-keys")])
        case .showFiles: CLICommand("list")
        case .protectFile: CLICommand("protect", arguments: [.value(.path), .optional("--group", .group)])
        case .protectFolder: CLICommand("protect", arguments: [.value(.folder), .optional("--group", .group)])
        case .approveFile: CLICommand("approve", arguments: [.value(.path), .option("--for", .time)])
        case .replaceContent: CLICommand("update", arguments: [.value(.path), .option("--from", .file)])
        case .addToGroup: CLICommand("groups", "add", arguments: [.value(.group), .value(.path)])
        case .removeFromGroup: CLICommand("groups", "remove", arguments: [.value(.group), .value(.path)])
        case .unprotectFile: CLICommand("unprotect", arguments: [.value(.path)])
        case .deleteFile: CLICommand("delete", arguments: [.option("--id", .id)])
        case .unprotectFolder: CLICommand("unprotect", arguments: [.option("--dir", .folder)])
        case .restoreFile: CLICommand("undelete", arguments: [.value(.id)])
        case .purgeFile: CLICommand("purge", arguments: [.value(.id)])
        case .purgeOldVersions: CLICommand("purge", arguments: [.flag("--versions"), .value(.id)])
        case .deleteGroup: CLICommand("groups", "delete", arguments: [.value(.group)])
        case .showGroups: CLICommand("groups", "list")
        case .unlockGroupTogether: CLICommand("groups", "set", arguments: [.value(.group), .flag("--unlock-together")])
        case .unlockGroupSeparately: CLICommand("groups", "set", arguments: [.value(.group), .flag("--no-unlock-together")])
        case .approveGroup: CLICommand("approve", arguments: [.option("--group", .group), .optional("--for", .time)])
        case .openWindow, .finishSetup, .checkForUpdates, .quit, .openSettingsPane, .showAbout, .allowBackgroundItems, .turnOnFileSystem,
             .allowNotifications, .revealInFinder, .copyCLICommand, .editGroups, .chooseMenuBarIcon: nil
        }
    }
}
