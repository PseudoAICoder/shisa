import Foundation
import ShisaCore

public enum ListText {
    public static let noLink = "(no link)"

    /// The path of each file, by its id.
    public static func names(_ items: [ListItem]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items.map { ($0.entry.file.id, $0.entry.displayPath) })
    }

    public static func lines(items: [ListItem], folders: [VaultFolder] = [], groups: [GroupInfo] = [], missing: Set<String> = []) -> [String] {
        let marked = GroupText.marked(groups)
        return fileLines(items: items, marked: marked) + FolderText.listLines(folders, marked: marked, missing: missing)
    }

    public static func fileLines(items: [ListItem], marked: Set<String> = []) -> [String] {
        guard !items.isEmpty else { return ["No protected files. Protect one with `shisa protect PATH`."] }
        let rows = items.map { item -> [String] in
            let entry = item.entry
            let base: String = switch (entry.file.state, item.readableUntil) {
            case (.deleted, _): "deleted"
            case (.active, let until?): "readable until \(Format.clock(until))"
            case (.active, nil): "locked"
            }
            let state = item.versions.isEmpty ? base : "\(base), +\(item.versions.count) old"
            let links = entry.links.isEmpty ? noLink : entry.links.map(\.path).joined(separator: ", ")
            return [entry.file.id, links, GroupText.names(entry.file.groups, marked: marked), "\(entry.file.size) B", state]
        }
        let header = ["ID", "LINKS", "GROUPS", "SIZE", "STATE"]
        let widths = (0..<header.count - 1).map { column in
            max(header[column].count, rows.map { $0[column].count }.max() ?? 0)
        }
        func render(_ row: [String]) -> String {
            (0..<widths.count).map { Format.pad(row[$0], widths[$0]) }.joined(separator: "  ") + "  " + row[header.count - 1]
        }
        return [render(header)] + rows.map(render)
    }
}

public enum StatusReportText {
    public static func lines(report: StatusReport, items: [ListItem], now: Date = Date()) -> [String] {
        let names = ListText.names(items)
        let active = items.filter { $0.entry.file.state == .active }.count
        let deleted = items.count - active
        let versions = items.reduce(0) { $0 + $1.versions.count }
        var lines = [
            "daemon      running",
            "mount       \(report.mounted ? "up" : "DOWN: protected paths cannot be read")",
            "gate mode   \(report.gateMode.rawValue)",
            "files       \(active) protected" + (deleted > 0 ? ", \(deleted) deleted (until `shisa purge`)" : "")
                + (versions > 0 ? ", \(versions) old version\(versions == 1 ? "" : "s") (until `shisa purge --versions`)" : ""),
        ]
        let platform = MacPlatformChecks()
        for result in report.checks {
            let check = DoctorCheck(result, platform: platform, nativeCheck: report.nativeCheck)
            let label: String
            switch check.id {
            case .moduleInUse where check.status == .fail: label = "WRONG COPY"
            case .fileSystemOff: label = "OFF"
            default:
                lines += check.lines
                continue
            }
            lines.insert(contentsOf: ["module      \(label): \(check.detail)"] + (check.fix.map { ["            fix: \($0)"] } ?? []), at: 2)
        }
        if report.grants.isEmpty {
            lines.append("approvals   none live")
        } else {
            lines.append("approvals   \(report.grants.count) live")
            for grant in report.grants {
                lines.append("            \(names[grant.fileID] ?? grant.fileID)  \(grant.source.rawValue), until \(Format.until(grant.until, now: now))")
            }
        }
        if report.problems.isEmpty {
            lines.append("links       all intact")
        } else {
            lines.append("links       \(report.problems.count) need attention")
            for problem in report.problems {
                lines.append("            \(problem.path)  \(describe(problem))")
            }
        }
        if !report.missingFolders.isEmpty {
            lines.append("folders     \(report.missingFolders.count) watched folder\(report.missingFolders.count == 1 ? " is" : "s are") missing")
            for path in report.missingFolders {
                lines.append("            \(path)  \(FolderText.missingAdvice(path))")
            }
        }
        lines += FolderText.skippedLines(report.skippedFiles)
        lines += GroupText.statusLines(report.groups)
        return lines + limitLines
    }

    /// The text of `shisa status` when no genuine daemon answers.
    public static let notRunningLines = [
        "daemon      NOT RUNNING or not genuine: protected paths read as 'No such file or directory' until it starts",
    ] + limitLines

    static let limitLines = [
        "",
        "What Phase 1 does not protect against:",
        "  \(Limits.anonymousReaders)",
        "  \(Limits.grantEnd)",
    ]

    public static func describe(_ problem: LinkProblem) -> String {
        switch problem.kind {
        case .missing: "the link was removed; while the daemon runs, Shisa marks the file deleted in a few seconds"
        case .replaced:
            "a tool replaced the link with a plain file; Shisa asks for approval before it protects the new content"
                + (ShellText.pathWord(problem.path).map { ". If you did not approve, run `shisa protect \($0)`" } ?? "")
        case .wrongTarget: "another link uses this path; move it away, or run `shisa delete \(problem.fileID)`"
        case .folderMissing: "its folder is missing; bring the folder back, or run `shisa delete \(problem.fileID)`"
        case .volumeMissing: "its volume is not mounted; mount it, or run `shisa delete \(problem.fileID)`"
        }
    }
}
