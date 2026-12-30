public struct ApprovalPresentation: Sendable {
    public struct Section: Sendable {
        public let title: String
        public let rows: [String]

        public init(title: String, rows: [String]) {
            self.title = title
            self.rows = rows
        }
    }

    public let title: String
    public let detail: String
    public let warning: String?
    public let destructive: Bool
    public let sections: [Section]
    public private(set) var accessSeconds: Int?
    public private(set) var maximumSeconds = Config.maxWindowSeconds

    public init(title: String, detail: String, warning: String?, destructive: Bool, sections: [Section]) {
        self.title = title
        self.detail = detail
        self.warning = warning
        self.destructive = destructive
        self.sections = sections
    }

    private mutating func setAccessTime(_ request: ApprovalRequest, limit: Int) {
        let cap = min(limit, max(1, request.maximumSeconds ?? limit))
        maximumSeconds = min(Config.maxWindowSeconds, cap)
        accessSeconds = min(cap, max(1, request.requestedSeconds))
    }

    public init(request: ApprovalRequest) {
        let files = Self.section("Files", request.files.map(\.path))
        let requestedFiles = Self.section("Requested files", request.files.map(\.path))
        let companions = Self.section("Also unlocked", request.companions.files.map(\.path))
            + Self.groups(request.companions.groups, title: "Groups that unlock these files")
        let fileCount = request.files.count == 1 ? "this file" : PromptText.count(request.files.count, "file")
        let accessCount = PromptText.count(request.allFiles.count, "file")
        let accessSubject = request.allFiles.count == 1 ? "the file" : "the files"
        let duration = PromptText.duration(seconds: request.requestedSeconds)
        let unlocked = request.allFiles.count == 1 ? "it is unlocked" : "they are unlocked"
        let accessWarning = "Any program running under your account can read \(accessSubject) while \(unlocked)."
        let groupsWarning = "In a group with Unlock Together on, approval for one file also unlocks the other active files."

        func presentation(
            _ title: String, _ detail: String, warning: String? = nil, destructive: Bool = false,
            sections: [Section]? = nil
        ) -> Self {
            Self(title: title, detail: detail, warning: warning, destructive: destructive,
                 sections: (sections ?? files) + companions)
        }

        switch request.reason {
        case .open:
            self = presentation("Unlock \(accessCount) for a program?",
                                "A program tried to open a protected file.",
                                warning: accessWarning, sections: requestedFiles)
            setAccessTime(request, limit: Config.maxWindowSeconds)
        case .approve(let endOnLock):
            self = presentation("Unlock \(accessCount)?",
                                Self.lockPolicy(endOnLock ?? true),
                                warning: accessWarning, sections: requestedFiles)
            setAccessTime(request, limit: Config.maxCapSeconds)
        case .run(let commandLine, let endOnLock):
            self = presentation("Unlock \(accessCount) for a command?",
                                "Access lasts until the command ends, for up to \(duration). " + Self.lockPolicy(endOnLock ?? false),
                                warning: accessWarning,
                                sections: Self.section("Command", [PromptText.commandName(commandLine)]) + requestedFiles)
        case .unprotect:
            let folders = request.foldersToUnwatch ?? []
            var detail = "Shisa writes readable copies to the listed paths and keeps encrypted copies in the vault."
            if !folders.isEmpty {
                detail += " Shisa also stops watching the listed folders."
            }
            self = presentation("Remove protection from \(fileCount)?", detail,
                                warning: "The listed files will no longer require Shisa approval.",
                                sections: files + Self.section("Folders to stop watching", folders))
        case .update:
            self = presentation("Replace the content of \(fileCount)?",
                                "Shisa stores the previous content as an encrypted version.")
        case .reimport(let revived):
            let revivedIDs = Set(revived)
            let returning = request.files.filter { revivedIDs.contains($0.id) }
            let remaining = request.files.filter { !revivedIDs.contains($0.id) }
            let groups = Self.groups(returning.flatMap(\.groups))
            var detail = "Shisa imports the new content and keeps the previous content as encrypted versions."
            if !returning.isEmpty {
                detail += " Shisa restores the listed deleted files."
            }
            if !groups.isEmpty {
                detail += " The restored files return to their previous groups."
            }
            self = presentation("Import new content for \(fileCount)?", detail,
                                warning: groups.isEmpty ? nil : groupsWarning,
                                sections: Self.section("Files", remaining.map(\.path))
                                    + Self.section("Files to restore", returning.map(\.path))
                                    + groups)
        case .delete:
            self = presentation("Delete \(fileCount)?", "Shisa keeps an encrypted copy in the vault for recovery.")
        case .purge:
            let deleted = request.files.count == 1 ? "this deleted file" : PromptText.count(request.files.count, "deleted file")
            self = presentation("Permanently remove \(deleted)?",
                                "Shisa removes the encrypted copies and their previous versions.",
                                warning: "You cannot recover these files from this vault after removal.", destructive: true)
        case .purgeVersions:
            self = presentation("Permanently remove old versions of \(fileCount)?",
                                "Shisa removes the old versions and keeps the current content.",
                                warning: "You cannot recover these versions from this vault after removal.", destructive: true)
        case .addToGroup(let group):
            self = presentation("Add \(fileCount) to a group?", "Shisa adds the listed files to the group.",
                                warning: groupsWarning,
                                sections: files + Self.groups([group]))
        case .removeFromGroup(let group):
            self = presentation("Remove \(fileCount) from a group?", "The listed files stay protected.",
                                sections: files + Self.groups([group]))
        case .deleteGroup(let group, let deletedFiles, let folders):
            self = presentation("Delete this group?", "Shisa removes the group. Its files stay protected.",
                                sections: Self.groups([group]) + files + Self.section("Deleted files", deletedFiles ?? [])
                                    + Self.section("Watched folders", folders ?? []))
        case .markGroup(let group):
            self = presentation("Unlock the files in this group together?",
                                "Approval for a file in this group also unlocks its other active files.",
                                warning: "This setting applies to files added to the group in the future.",
                                sections: Self.groups([group]) + files)
        case .unmarkGroup(let group):
            self = presentation("Turn off Unlock Together for this group?",
                                "This group will stop unlocking files together.",
                                sections: Self.groups([group]) + files)
        case .protectFile(let path, let groups):
            self = presentation("Protect this file?", groups.isEmpty
                                ? "Shisa encrypts the file and requires approval to read it."
                                : "Shisa encrypts the file and adds it to the listed groups.",
                                warning: groups.isEmpty ? nil : groupsWarning,
                                sections: Self.section("Files", [path]) + Self.groups(groups))
        case .watch(let folder, let groups, let plainFiles, let plainPaths):
            let count = plainPaths?.count ?? plainFiles
            var detail = "Shisa watches this folder and asks before it protects new files."
            if count > 0 {
                detail += " It protects \(PromptText.count(count, "plain file")) now."
            }
            if !groups.isEmpty {
                detail += " Protected files in this folder join the listed groups."
            }
            self = presentation("Watch this folder?", detail,
                                warning: groups.isEmpty ? nil : groupsWarning,
                                sections: Self.section("Folder", [folder])
                                    + Self.section("Files to protect", plainPaths ?? [])
                                    + Self.section("Protected files to add to groups", request.files.map(\.path))
                                    + Self.groups(groups))
        case .protectNewFiles(let folder, let paths, let groups):
            let newFiles = paths.count == 1 ? "this new file" : PromptText.count(paths.count, "new file")
            self = presentation("Protect \(newFiles)?", groups.isEmpty
                                ? "Shisa encrypts the listed files from this watched folder."
                                : "Shisa encrypts the listed files and adds them to the listed groups.",
                                warning: groups.isEmpty ? nil : groupsWarning,
                                sections: Self.section("Folder", [folder]) + Self.section("Files", paths) + Self.groups(groups))
        case .undelete(let groups):
            self = presentation("Restore \(fileCount)?", groups.isEmpty
                                ? "Shisa restores the listed files as protected files."
                                : "Shisa restores the files as protected files and returns them to the listed groups.",
                                warning: groups.isEmpty ? nil : groupsWarning, sections: files + Self.groups(groups))
        case .backupSettings(let action):
            self = presentation("Change automatic backups?", action)
        case .replaceEmptyVault:
            self = presentation("Replace the empty vault?",
                                "Shisa creates a new device key and recovery key for the empty vault.",
                                warning: "Your current recovery key stops working.", destructive: true)
        }
    }

    public static func epoch(reason: String) -> Self {
        Self(title: "Update the vault device key?",
             detail: "Shisa will \(PromptText.clean(reason)). The vault opens after approval.",
             warning: nil, destructive: false, sections: [])
    }

    private static func lockPolicy(_ endOnLock: Bool) -> String {
        endOnLock
            ? "Access ends if the screen locks, the Mac sleeps, or you switch users."
            : "Access continues if the screen locks, the Mac sleeps, or you switch users."
    }

    private static func section(_ title: String, _ rows: [String]) -> [Section] {
        rows.isEmpty ? [] : [Section(title: title, rows: rows.map(PromptText.clean))]
    }

    private static func groups(_ groups: [String], title: String = "Groups") -> [Section] {
        section(title, GroupName.normalized(groups).map(GroupName.display))
    }
}
