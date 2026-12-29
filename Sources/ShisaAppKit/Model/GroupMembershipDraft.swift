import ShisaCore

struct GroupMembershipDraft {
    struct Change: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case add
            case remove
        }

        let kind: Kind
        let group: String
        let paths: [String]
    }

    private let paths: Set<String>
    private let original: [String: Set<String>]
    private var current: [String: Set<String>]

    init(rows: [FileRow]) {
        var paths: Set<String> = []
        var members: [String: Set<String>] = [:]
        for row in rows {
            guard case .file = row.kind, let path = row.path else { continue }
            paths.insert(path)
            for group in row.groups { members[group, default: []].insert(path) }
        }
        self.paths = paths
        original = members
        current = members
    }

    var groups: [String] { current.keys.sorted() }
    var hasChanges: Bool { current != original }

    func containsAllFiles(_ group: String) -> Bool { current[group] == paths }

    mutating func add(_ group: String) {
        guard GroupName.isValid(group), !paths.isEmpty else { return }
        current[group] = paths
    }

    mutating func remove(_ group: String) {
        current.removeValue(forKey: group)
    }

    var changes: [Change] {
        let additions = Self.changes(.add, from: original, to: current)
        let removals = Self.changes(.remove, from: current, to: original)
        return additions + removals
    }

    private static func changes(_ kind: Change.Kind, from before: [String: Set<String>], to after: [String: Set<String>]) -> [Change] {
        after.keys.sorted().compactMap { group in
            let paths = after[group, default: []].subtracting(before[group, default: []]).sorted()
            return paths.isEmpty ? nil : Change(kind: kind, group: group, paths: paths)
        }
    }
}
