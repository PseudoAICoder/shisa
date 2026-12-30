import Foundation
import ShisaCore
import Testing
@testable import ShisaClient
@testable import shisa

@Suite struct GroupTextTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let groups = [GroupInfo(name: "aws", unlockTogether: true, files: 2), GroupInfo(name: "dev", unlockTogether: false, files: 1),
                         GroupInfo(name: "gcp", unlockTogether: true, files: 1)]

    static func item(_ id: String, _ path: String, groups: [String]) -> ListItem {
        let file = VaultFile(id: id, name: "f", size: 10, mode: 0o600, groups: groups, added: now)
        return ListItem(entry: FileEntry(file: file, links: [VaultLink(id: "0123456789abcdef", fileID: id, path: path, added: now)]),
                        readableUntil: nil)
    }

    @Test func listShowsAGroupsColumnWithMarkedGroupsStarred() {
        let lines = ListText.lines(items: [Self.item("1111111111111111", "~/.aws/config", groups: ["aws", "dev"]),
                                           Self.item("2222222222222222", "~/.netrc", groups: [])],
                                   folders: [VaultFolder(id: "bb11cc22dd33ee44", path: "~/.aws", groups: ["aws", "dev"], added: Self.now)],
                                   groups: Self.groups)
        #expect(lines[0].contains("GROUPS"))
        #expect(lines[1].contains("  aws*,dev  "))
        #expect(lines[2].split(separator: " ")[2] == "-")
        #expect(lines.last == "~/.aws  aws*,dev  added 2027-01-15")
    }

    @Test func groupListIsATable() {
        #expect(GroupText.listLines(Self.groups) == [
            "GROUP  FILES  UNLOCK TOGETHER",
            "aws    2      yes",
            "dev    1      no",
            "gcp    1      yes",
        ])
        #expect(GroupText.listLines([]).first?.hasPrefix("No groups.") == true)
    }

    @Test func specialNamesStayDistinctAndOnOneLine() throws {
        let group = "中文,测试*\n"
        let formatted = #""中文,测试*\u{a}""#
        #expect(GroupText.names([group, "-"], marked: [group]) == formatted + #"*,"-""#)
        let info = GroupInfo(name: group, unlockTogether: true, files: 1)
        #expect(GroupText.listLines([info])[1].hasPrefix(formatted))
        let json = Data(#"{"ts":"2026-12-05T10:31:00.123Z","event":"group_add","group":"中文,测试*\n"}"#.utf8)
        let entry = AuditEntry(line: json)
        #expect(entry.groups == [group])
        #expect(entry.details == "group=" + formatted)
    }

    @Test func statusNamesTheGroupsThatUnlockTogether() {
        let report = StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [], groups: Self.groups)
        let lines = StatusReportText.lines(report: report, items: [])
        let start = lines.firstIndex(of: "groups      2 groups unlock together")
        #expect(start != nil)
        if let start {
            #expect(lines[start + 1] == "            aws  2 files")
            #expect(lines[start + 2] == "            gcp  1 file")
        }
        let none = StatusReportText.lines(report: StatusReport(mounted: true, gateMode: .hold, grants: [], problems: [],
                                                               groups: [Self.groups[1]]), items: [])
        #expect(!none.contains { $0.hasPrefix("groups") })
    }

    @Test func changeLinesNameTheFilesAndTheMark() {
        let report = GroupReport(group: Self.groups[0], changed: ["~/.aws/config"])
        #expect(GroupChangeText.lines(report, verb: "Added", preposition: "to", nothing: "every file was already in the group") == [
            "Added 1 file to the group aws:",
            "  ~/.aws/config",
            "The group aws has 2 files. The group unlocks together.",
        ])
        let nothing = GroupChangeText.lines(GroupReport(group: Self.groups[1]), verb: "Removed", preposition: "from",
                                            nothing: "none of the files was in the group")
        #expect(nothing == ["Nothing changed: none of the files was in the group dev."])
    }
}
