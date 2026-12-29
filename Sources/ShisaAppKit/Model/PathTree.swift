import Foundation
import ShisaCore

struct GroupList: Comparable, Sendable {
    let names: [String]

    init(_ groups: [String]) {
        names = GroupName.normalized(groups)
    }

    var label: String { names.map(GroupName.display).joined(separator: ", ") }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.names.lexicographicallyPrecedes(rhs.names)
    }
}

struct PathRow: Identifiable {
    let id: String
    let path: String
    let file: FileRow?
    let groups: GroupList
    var title: String
    var depth = 0
    var expandable = false

    init(_ path: String, file: FileRow? = nil) {
        self.path = path
        self.file = file
        groups = GroupList(file?.groups ?? [])
        id = file?.id ?? "path:\(path)"
        title = path
    }

    private init(folder: String, first: String) {
        id = "branch:\(folder.utf8.count):\(folder):\(first)"
        file = nil
        groups = GroupList([])
        path = folder
        title = folder
        expandable = true
    }

    var state: String { file?.state ?? "" }
    var versions: Int { file?.oldVersionCount ?? 0 }
    var editable: FileRow? {
        guard let file, case .file = file.kind, file.path != nil else { return nil }
        return file
    }

    static func files(_ rows: [FileRow], sort: KeyPathComparator<PathRow>?, closed: Set<String>, treeView: Bool = true) -> [PathRow] {
        let entries = rows.flatMap { [$0] + $0.children }.map { PathRow($0.name, file: $0) }
        return tree(entries, sort: sort, closed: closed, treeView: treeView)
    }

    static func tree(_ entries: [PathRow], sort: KeyPathComparator<PathRow>? = nil, closed: Set<String>, treeView: Bool = true) -> [PathRow] {
        let primary = sort.flatMap { $0.keyPath == \.path ? nil : $0 }
        let descending = primary == nil && sort?.order == .reverse
        let sorted = entries.sorted { lhs, rhs in
            if let primary {
                let order = primary.compare(lhs, rhs)
                if order != .orderedSame { return order == .orderedAscending }
            }
            let order = lhs.path.localizedStandardCompare(rhs.path)
            if order == .orderedSame { return lhs.id < rhs.id }
            return order == (descending ? .orderedDescending : .orderedAscending)
        }
        guard treeView else { return sorted }
        var output: [PathRow] = []
        func append(_ rows: ArraySlice<PathRow>, prefix: String, depth: Int) {
            var rest = rows
            while let first = rest.first {
                let tail = first.path.dropFirst(prefix.count)
                let component = tail.prefix { $0 != "/" }
                let folder = prefix + component
                let childPrefix = folder + "/"
                let run = rest.prefix { row in
                    if case .folder = row.file?.kind, row.path == folder { return true }
                    return row.path.hasPrefix(childPrefix)
                }
                if run.count > 1 {
                    var branchPath = String(folder)
                    while true {
                        let start = branchPath.count + 1
                        let next = first.path.dropFirst(start).prefix { $0 != "/" }
                        guard !next.isEmpty else { break }
                        let candidate = branchPath + "/" + next
                        guard run.allSatisfy({ row in
                            if case .folder = row.file?.kind, row.path == candidate { return true }
                            return row.path.hasPrefix(candidate + "/")
                        }) else { break }
                        branchPath = candidate
                    }
                    let watched = run.first { $0.path == branchPath }
                    var branch = watched ?? PathRow(folder: branchPath, first: first.id)
                    branch.title = branchPath.isEmpty ? "/" : String(branchPath.dropFirst(prefix.count))
                    branch.expandable = true
                    branch.depth = depth
                    output.append(branch)
                    if !closed.contains(branch.id) {
                        let children = run.filter { $0.id != watched?.id }
                        append(children[...], prefix: branchPath + "/", depth: depth + 1)
                    }
                    rest = rest.dropFirst(run.count)
                } else {
                    var leaf = first
                    leaf.title = String(tail)
                    leaf.depth = depth
                    output.append(leaf)
                    rest = rest.dropFirst()
                }
            }
        }
        append(sorted[...], prefix: "", depth: 0)
        return output
    }
}
