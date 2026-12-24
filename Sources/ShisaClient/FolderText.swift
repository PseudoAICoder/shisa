import Darwin
import Foundation
import ShisaCore

public enum FolderText {
    public static func isFolder(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path(percentEncoded: false), &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    public static func missing(_ folders: [VaultFolder], paths: VaultPaths) -> Set<String> {
        Set(folders.filter { !FolderRules.isFolder(paths.expand($0.path)) }.map(\.path))
    }

    public static func stopped(naming named: [String], in folders: [VaultFolder]) -> [VaultFolder] {
        folders.filter { named.contains($0.path) }
    }

    public static func skipReason(_ skip: FolderSkip) -> String {
        switch skip.reason {
        case .tooLarge: "larger than \(VaultStore.maxFileSizeText). Keep it out of the folder, or accept that it stays a plain file."
        case .unreadable: "Shisa cannot read it. Make it readable to your user; Shisa looks at it again when it changes."
        case .failed: "Shisa could not protect it (\(skip.detail)). Fix the cause; Shisa asks again when it changes."
        case .hardLinked: "it has more than one hard link, and protecting it would overwrite the content that the other links share. Copy it to a new file in the folder and remove this one."
        case .refused:
            "the approval prompt to protect it was refused or not answered. "
                + (ShellText.pathWord(skip.path).map { "Run `shisa protect \($0)` to protect it" } ?? "Run `shisa protect` with its path to protect it")
                + ", or move it out of the folder; Shisa asks again when it changes."
        case .awaitingApproval: "waits for the approval prompt that protects it. After a refused prompt, Shisa waits up to 15 minutes before it asks again for this folder."
        }
    }

    public static func protectLines(_ report: FolderReport) -> [String] {
        let path = report.folder.path
        var lines: [String] = []
        if report.protected.isEmpty {
            lines.append("No files in \(path) to protect yet.")
        } else {
            lines.append("Protected \(report.protected.count) file\(report.protected.count == 1 ? "" : "s") in \(path). The originals were overwritten and removed:")
            lines += report.protected.map { "  \($0.displayPath) (\(Format.bytes($0.file.size)))" }
        }
        if !report.skipped.isEmpty {
            lines.append("Left as plain files:")
            lines += report.skipped.map { "  \($0.path): \(skipReason($0))" }
        }
        lines.append("\(path) is now a watched folder: Shisa asks for approval before it protects a new file that appears in it. "
            + (ShellText.pathWord(path).map { "Stop with `shisa unprotect --dir \($0)`." } ?? "Stop with `shisa unprotect` and the folder path."))
        if let subfolders = subfoldersLine(report) { lines.append(subfolders) }
        if !report.protected.isEmpty {
            lines.append("Old copies may still exist in backups; consider rotating these credentials.")
        }
        return lines
    }

    public static func subfoldersLine(_ report: FolderReport) -> String? {
        guard !report.subfolders.isEmpty else { return nil }
        let names = report.subfolders.map { $0 + "/" }.joined(separator: ", ")
        let noun = report.subfolders.count == 1 ? "subfolder" : "subfolders"
        return "Not watched: files in the \(noun) \(names) (only files directly in \(report.folder.path) are watched)."
    }

    public static func skippedLines(_ skips: [FolderSkip]) -> [String] {
        guard !skips.isEmpty else { return [] }
        let count = skips.count == 1 ? "1 file in a watched folder is" : "\(skips.count) files in watched folders are"
        return ["skipped     \(count) not protected"] + skips.map { "            \($0.path)  \(skipReason($0))" }
    }

    public static func unprotectLines(stopped: [VaultFolder], entries: [FileEntry]) -> [String] {
        stopped.map { "Stopped watching \($0.path)" } + entries.map {
            "Unprotected \($0.displayPath) as a plain file (mode 0600) and marked file \($0.file.id) deleted. "
                + "Its encrypted copy stays until `shisa purge \($0.file.id)`."
        }
    }

    public static func listLines(_ folders: [VaultFolder], marked: Set<String> = [], missing: Set<String>) -> [String] {
        guard !folders.isEmpty else { return [] }
        let width = folders.map(\.path.count).max() ?? 0
        let groups = folders.map { GroupText.names($0.groups, marked: marked) }
        let groupWidth = groups.map(\.count).max() ?? 0
        let rows = zip(folders, groups).map { folder, group in
            Format.pad(folder.path, width) + "  " + Format.pad(group, groupWidth) + "  added " + Format.day(folder.added)
                + (missing.contains(folder.path) ? "  MISSING on disk" : "")
        }
        return ["", "Watched folders:"] + rows
    }

    public static func missingAdvice(_ path: String) -> String {
        guard let word = ShellText.pathWord(path) else {
            return "the folder is missing; create it again, or run `shisa unprotect` with the folder path to stop watching it"
        }
        return "the folder is missing; create it again with `mkdir \(word)`, or run `shisa unprotect --dir \(word)` to stop watching it"
    }
}
