import Foundation

/// The texts shown to the user. The system shows a prompt as "shisad is trying to <reason>.", so every reason is a
/// verb phrase that completes that sentence.
public enum PromptText {
    public static func timeBreakdown(seconds: Int) -> String {
        "\(seconds / 3600)h \(seconds / 60 % 60)m \(seconds % 60)s"
    }

    public static func reason(for request: ApprovalRequest) -> String {
        reason(for: request, accessSeconds: nil)
    }

    public static func reason(for request: ApprovalRequest, accessSeconds: Int?) -> String {
        switch request.reason {
        case .open:
            let subject = withCompanions(request.files, request.companions)
            if let accessSeconds { return "unlock \(subject) for \(duration(seconds: accessSeconds))" }
            return "unlock \(subject) for a program that is opening it"
        case .approve:
            let subject = request.files.count == 1
                ? withCompanions(request.files, request.companions)
                : fileCount(request.files, adding: request.companions)
            return "unlock \(subject) for \(duration(seconds: accessSeconds ?? request.requestedSeconds))"
        case .unprotect:
            return "unprotect \(pathOrCount(request.files))"
        case .run(let commandLine, _):
            return "unlock \(fileCount(request.files, adding: request.companions)) for \(commandName(commandLine))"
        case .update:
            return "replace the protected content of \(firstPath(request.files))"
        case .reimport(let revived):
            guard request.files.count > 1 else {
                return "replace the protected content of \(firstPath(request.files)) with the file's new content"
                    + regrouping(request.files, revived: revived)
            }
            return "replace the protected content of \(request.files.count) files with their new content"
                + regrouping(request.files, revived: revived)
        case .delete:
            return "delete \(firstPath(request.files))"
        case .purge:
            let subject = request.files.count == 1 ? firstPath(request.files) : "\(request.files.count) deleted files"
            return "remove \(subject) for good"
        case .purgeVersions:
            return "remove the old versions of \(pathOrCount(request.files)) for good"
        case .addToGroup(let group):
            return "add \(pathOrCount(request.files)) to \(groupNames([group]))"
        case .removeFromGroup(let group):
            return "remove \(pathOrCount(request.files)) from \(groupNames([group]))"
        case .deleteGroup(let group, _, _):
            return "delete \(groupNames([group])) and keep its files protected"
        case .markGroup(let group):
            let count = request.files.count
            guard count < 2 else { return "unlock the \(count) files of \(groupNames([group])) together" }
            return "unlock the files of \(groupNames([group])) together (it has \(count == 0 ? "no files" : "1 file") now)"
        case .unmarkGroup(let group):
            return "stop unlocking \(groupNames([group])) together"
        case .protectFile(let path, let groups):
            return "protect \(displayPath(path))" + (groups.isEmpty ? "" : " and add it to \(groupNames(groups))")
        case .watch(let folder, let groups, let plainFiles, _):
            return watching(displayPath(folder), groups: groups, plainFiles: plainFiles, protectedFiles: request.files.count)
        case .protectNewFiles(let folder, let paths, let groups):
            return "protect \(newFiles(paths, in: folder))" + (groups.isEmpty ? "" : " and add \(paths.count == 1 ? "it" : "them") to \(groupNames(groups))")
        case .undelete(let groups):
            return "undelete \(firstPath(request.files))" + (groups.isEmpty ? "" : " and put it back in \(groupNames(groups))")
        case .backupSettings(let action): return action
        case .replaceEmptyVault:
            return "make a new recovery key for the empty vault. The recovery key that you have now stops working"
        }
    }

    public static func retryNotice(windowSeconds: Int) -> String {
        "Approved. Run the command again within \(windowSeconds) s."
    }

    static func fileCount(_ files: [FileRef], adding companions: Companions = .none) -> String {
        let total = files.count + companions.files.count
        let shared = sharedGroups(files)
        let added = companions.groups.filter { !shared.contains($0) }
        let labels = (shared.isEmpty ? [firstPath(files)] : shared.map(GroupName.display)) + added.map(GroupName.display)
        return "\(total) \(total == 1 ? "file" : "files") (\(labels.joined(separator: ", ")))"
    }

    /// What a re-import adds when deleted files that have groups come back: they go back in those groups.
    static func regrouping(_ files: [FileRef], revived: [String]) -> String {
        let returning = files.filter { revived.contains($0.id) && !$0.groups.isEmpty }
        guard let first = returning.first else { return "" }
        let all = GroupName.normalized(returning.flatMap(\.groups))
        guard returning.count > 1 else {
            return " and put \(files.count == 1 ? "it" : firstPath(returning)) back in \(groupNames(first.groups))"
        }
        let subject = returning.count == files.count ? "them" : "\(returning.count) of them"
        guard returning.allSatisfy({ Set($0.groups) == Set(first.groups) }) else {
            return " and put \(subject) back in their groups (\(all.map(GroupName.display).joined(separator: ", ")))"
        }
        return " and put \(subject) back in \(groupNames(all))"
    }

    static let namedCompanionLimit = 3

    static func count(_ number: Int, _ noun: String) -> String {
        "\(number) \(noun)\(number == 1 ? "" : "s")"
    }

    static func watching(_ folder: String, groups: [String], plainFiles: Int, protectedFiles: Int) -> String {
        let plain = "its \(count(plainFiles, "file"))"
        let protected = "its \(count(protectedFiles, "protected file"))"
        guard !groups.isEmpty else { return "watch \(folder)" + (plainFiles > 0 ? " and protect \(plain)" : "") }
        let names = groupNames(groups)
        switch (plainFiles > 0, protectedFiles > 0) {
        case (true, false): return "watch \(folder), protect \(plain) and put them in \(names)"
        case (false, true): return "watch \(folder) and put \(protected) in \(names)"
        case (true, true): return "watch \(folder), protect \(plain) and put them and \(protected) in \(names)"
        case (false, false): return "watch \(folder) with \(names)"
        }
    }

    /// The new files of a watched folder: each path up to `namedCompanionLimit` files, a count and the folder otherwise.
    static func newFiles(_ paths: [String], in folder: String) -> String {
        guard paths.count > 1 else { return "the new file \(displayPath(paths.first ?? folder))" }
        guard paths.count > namedCompanionLimit else { return "the new files " + listed(paths.map(displayPath)) }
        return "\(paths.count) new files in \(displayPath(folder))"
    }

    /// The first of `files` with its companions: each path when there are at most `namedCompanionLimit` companions,
    /// a count otherwise.
    static func withCompanions(_ files: [FileRef], _ companions: Companions) -> String {
        guard !companions.isEmpty else { return firstPath(files) }
        let labels = " (\(companions.groups.map(GroupName.display).joined(separator: ", ")))"
        let count = companions.files.count
        guard count > namedCompanionLimit else {
            return listed([firstPath(files)] + companions.files.map { displayPath($0.path) }) + labels
        }
        return "\(firstPath(files)) and \(count) other files" + labels
    }

    static func listed(_ items: [String]) -> String {
        guard let last = items.last, items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    static func pathOrCount(_ files: [FileRef]) -> String {
        files.count == 1 ? firstPath(files) : "\(files.count) files"
    }

    static func sharedGroups(_ files: [FileRef]) -> [String] {
        guard let first = files.first else { return [] }
        return GroupName.normalized(files.dropFirst().reduce(Set(first.groups)) { $0.intersection($1.groups) })
    }

    static func groupNames(_ groups: [String]) -> String {
        let names = GroupName.normalized(groups).map(GroupName.display)
        return names.count == 1 ? "the group \(names[0])" : "the groups \(names.joined(separator: ", "))"
    }

    static func firstPath(_ files: [FileRef]) -> String {
        files.first.map { displayPath($0.path) } ?? "nothing"
    }

    private static func displayPath(_ path: String) -> String {
        let path = clean(path)
        let limit = 64
        guard path.count > limit else { return path }
        let prefixLength = 16
        return "\(path.prefix(prefixLength))…\(path.suffix(limit - prefixLength - 1))"
    }

    static func commandName(_ commandLine: [String]) -> String {
        guard let program = commandLine.first, let name = program.split(separator: "/").last else { return "a command" }
        return clean(String(name))
    }

    package static func duration(seconds: Int) -> String {
        let total = max(seconds, 0)
        let parts = [(total / 3600, "hour"), (total % 3600 / 60, "minute"), (total % 60, "second")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return parts.isEmpty ? "0 seconds" : parts.joined(separator: " ")
    }

    static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: "?"
            default: scalar
            }
        }))
    }
}
