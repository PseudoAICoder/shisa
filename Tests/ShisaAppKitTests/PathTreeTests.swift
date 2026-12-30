import Foundation
import ShisaCore
import ShisaTestSupport
import Testing
@testable import ShisaAppKit

@Suite struct PathTreeTests {
    @Test func onlySharedDirectoriesBranch() throws {
        let paths = ["~/dev/work/a/x", "~/dev/work/a/y", "~/dev/work/b/c/z"]
        let entries = paths.map { PathRow($0) }
        let rows = PathRow.tree(entries, closed: [])
        #expect(rows.map(\.title) == ["~/dev/work", "a", "x", "y", "b/c/z"])
        #expect(rows.map(\.depth) == [0, 1, 2, 2, 1])
        let nested = try #require(rows.first { $0.title == "a" })
        #expect(PathRow.tree(entries, closed: [nested.id]).map(\.title) == ["~/dev/work", "a", "b/c/z"])
        #expect(PathRow.tree([entries[0]], closed: []).first?.title == paths[0])
    }

    @Test func reversePrimarySortKeepsTiesInAscendingPathOrder() {
        let rows = ["b", "d", "c", "a"].map { name in
            FileRow(kind: .file(Sample.item("~/keys/\(name)", id: name)), state: ["b", "d"].contains(name) ? "Open" : "Locked")
        }
        let tree = PathRow.files(rows, sort: KeyPathComparator(\.state, order: .reverse), closed: [])
        #expect(tree.map(\.title) == ["~/keys", "b", "d", "a", "c"])
        #expect(Set(tree.map(\.id)).count == tree.count)
        #expect(tree.compactMap(\.editable).map(\.id) == ["file:b", "file:d", "file:a", "file:c"])
        let reverse = PathRow.files(rows, sort: KeyPathComparator(\.path, order: .reverse), closed: [])
        #expect(reverse.map(\.title) == ["~/keys", "d", "c", "b", "a"])
    }

    @Test func groupsCompareByNameAndKeepTheTreeAcrossDistinctLists() {
        let groups = [["E", "D", "A"], ["C", "A"], ["B", "A", "D"], ["C", "B", "A"], ["B", "A"], ["A", "B"]]
        let rows = groups.enumerated().map { index, names in
            FileRow(kind: .file(Sample.item("~/work/keys/\(index)", id: String(index), groups: names)), state: "Locked")
        }
        let tree = PathRow.files(rows, sort: KeyPathComparator(\.groups), closed: [])
        #expect(tree.map(\.title) == ["~/work/keys", "4", "5", "3", "2", "1", "0"])
        #expect(tree.dropFirst().map { $0.groups.label } == ["A, B", "A, B", "A, B, C", "A, B, D", "A, C", "A, D, E"])
        let reverse = PathRow.files(rows, sort: KeyPathComparator(\.groups, order: .reverse), closed: [])
        #expect(reverse.map(\.title) == ["~/work/keys", "0", "1", "2", "3", "4", "5"])
        #expect(GroupList(["A", "B"]) < GroupList(["A, B"]))
    }

    @Test func repeatedFoldersKeepGlobalSortOrderAndCollapseIndependently() throws {
        let rows = ["a/1", "a/2", "b/3", "a/4", "a/5"].enumerated().map { index, path in
            FileRow(kind: .file(Sample.item("~/\(path)", id: path, versions: index)), state: "Locked")
        }
        let sort = KeyPathComparator(\PathRow.versions)
        let tree = PathRow.files(rows, sort: sort, closed: [])
        #expect(tree.map(\.title) == ["~", "a", "1", "2", "b/3", "a", "4", "5"])
        let first = try #require(tree.first { $0.title == "a" })
        let collapsed = PathRow.files(rows, sort: sort, closed: [first.id])
        #expect(collapsed.map(\.title) == ["~", "a", "b/3", "a", "4", "5"])
    }

    @Test func flatViewShowsFullPathsEvenWhenBranchesAreClosed() {
        let rows = FileList.rows(FileListTests().state)
        let flat = PathRow.files(rows, sort: KeyPathComparator(\.state, order: .reverse), closed: ["folder:f"], treeView: false)
        #expect(flat.map(\.title) == ["~/keys", "~/.netrc", "~/keys/a"])
        #expect(flat.allSatisfy { !$0.expandable && $0.depth == 0 && $0.title == $0.path })
    }

    @Test func watchedFolderKeepsItsActionsAndFilteredSelection() {
        let state = FileListTests().state
        let rows = PathRow.files(FileList.rows(state, showsDeleted: true), sort: nil, closed: [])
        let selected = Set(rows.compactMap(\.editable).map(\.id))
        #expect(selected == ["file:a", "file:n"])
        #expect(rows.contains { $0.id == "folder:f" && $0.expandable })
        let visible = PathRow.files(FileList.rows(state, search: "AWS"), sort: nil, closed: [])
        #expect(selected.intersection(visible.map(\.id)) == ["file:a"])
    }
}
