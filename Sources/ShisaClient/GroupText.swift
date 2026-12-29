import Foundation
import ShisaCore

public enum GroupText {
    public static func marked(_ groups: [GroupInfo]) -> Set<String> {
        Set(groups.filter(\.unlockTogether).map(\.name))
    }

    public static func names(_ groups: [String], marked: Set<String>) -> String {
        groups.isEmpty ? "-" : groups.map { GroupName.display($0) + (marked.contains($0) ? "*" : "") }.joined(separator: ",")
    }

    public static func fileCount(_ count: Int) -> String {
        "\(count) file\(count == 1 ? "" : "s")"
    }

    public static func listLines(_ groups: [GroupInfo]) -> [String] {
        guard !groups.isEmpty else { return ["No groups. Put a file in one with `shisa groups add GROUP PATH`."] }
        let header = ["GROUP", "FILES", "UNLOCK TOGETHER"]
        let rows = groups.map { [GroupName.display($0.name), "\($0.files)", $0.unlockTogether ? "yes" : "no"] }
        let widths = (0..<2).map { column in max(header[column].count, rows.map { $0[column].count }.max() ?? 0) }
        return ([header] + rows).map { Format.pad($0[0], widths[0]) + "  " + Format.pad($0[1], widths[1]) + "  " + $0[2] }
    }

    public static func statusLines(_ groups: [GroupInfo]) -> [String] {
        let marked = groups.filter(\.unlockTogether)
        guard !marked.isEmpty else { return [] }
        let count = marked.count == 1 ? "1 group unlocks" : "\(marked.count) groups unlock"
        return ["groups      \(count) together"] + marked.map { "            \(GroupName.display($0.name))  \(fileCount($0.files))" }
    }
}

public enum GroupChangeText {
    public static func lines(_ report: GroupReport, verb: String, preposition: String, nothing: String) -> [String] {
        let name = GroupName.display(report.group.name)
        guard !report.changed.isEmpty else { return ["Nothing changed: \(nothing) \(name)."] }
        let mark = report.group.unlockTogether ? " The group unlocks together." : ""
        return ["\(verb) \(GroupText.fileCount(report.changed.count)) \(preposition) the group \(name):"]
            + report.changed.map { "  \($0)" }
            + ["The group \(name) has \(GroupText.fileCount(report.group.files)).\(mark)"]
    }

    static func markLine(_ group: GroupInfo) -> String {
        group.unlockTogether
            ? "The group \(GroupName.display(group.name)) unlocks together: one approval of a file in it unlocks all its \(GroupText.fileCount(group.files))."
            : "The group \(GroupName.display(group.name)) does not unlock together: each file asks for its own approval."
    }
}
