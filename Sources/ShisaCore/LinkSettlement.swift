import Foundation

/// The timing of link events (spec 4.12). A link is looked at when no event came for `settleSeconds`. A link that is
/// gone is marked deleted only when it stays gone for `removalGraceSeconds`, so a tool that removes a file and writes
/// it again a moment later gets a re-import prompt, not a delete.
public enum LinkRules {
    public static let settleSeconds: TimeInterval = FolderRules.quietSeconds
    public static let removalGraceSeconds: TimeInterval = 10
    /// Links past this count get no event watch; the periodic link check still covers them.
    public static let maxWatches = 1024
}

/// What Shisa did, or only reports, for one link after its settle delay.
public enum LinkOutcome: Equatable, Sendable {
    case removed
    case trashed
    case reimported
    case revived
    case reimportDeclined
    case folderMissing
    case volumeMissing
    case wrongTarget
    case reimportFailed(String)
}

public struct SettledLink: Equatable, Sendable {
    public var path: String
    public var fileID: String
    public var outcome: LinkOutcome

    public init(path: String, fileID: String, outcome: LinkOutcome) {
        self.path = path
        self.fileID = fileID
        self.outcome = outcome
    }
}

/// A plain file that replaced a link and is quiet, or a new file in a watched folder at the link path of a deleted file:
/// its content goes into the vault only after an approval.
public struct ReplacedLink: Equatable, Sendable {
    public var linkID: String
    public var fileID: String
    public var path: String
    public var stamp: FileStamp

    public init(linkID: String, fileID: String, path: String, stamp: FileStamp) {
        self.linkID = linkID
        self.fileID = fileID
        self.path = path
        self.stamp = stamp
    }
}

/// The result of one settle pass: what to tell the user, the links to look at again after the settle delay, and the
/// replaced links that wait for one approval prompt.
public struct LinkSettlement: Equatable, Sendable {
    public var settled: [SettledLink] = []
    public var retry: Set<String> = []
    public var replaced: [ReplacedLink] = []

    public init(settled: [SettledLink] = [], retry: Set<String> = [], replaced: [ReplacedLink] = []) {
        self.settled = settled
        self.retry = retry
        self.replaced = replaced
    }
}

/// The text of one `links_settled` event and the paths that it is about. Never includes file content.
public struct LinkNotice: Equatable, Sendable {
    public let message: String
    public let subtitle: String
    public let files: [String]

    /// One notice for each kind of outcome. `startup` marks changes found when the daemon started.
    public static func notices(for settled: [SettledLink], startup: Bool) -> [LinkNotice] {
        let prefix = startup ? "While Shisa was not running: " : ""
        var notices: [LinkNotice] = []
        for kind in Kind.allCases {
            let members = settled.filter { Kind($0.outcome) == kind }
            guard let first = members.first else { continue }
            let text = members.count == 1 ? one(first) : many(kind, count: members.count)
            notices.append(LinkNotice(message: prefix + text, subtitle: members.count == 1 ? first.path : "\(members.count) files",
                                      files: members.map(\.path)))
        }
        return notices
    }

    private enum Kind: CaseIterable {
        case removed, trashed, reimported, revived, reimportDeclined, folderMissing, volumeMissing, wrongTarget, reimportFailed

        init(_ outcome: LinkOutcome) {
            switch outcome {
            case .removed: self = .removed
            case .trashed: self = .trashed
            case .reimported: self = .reimported
            case .revived: self = .revived
            case .reimportDeclined: self = .reimportDeclined
            case .folderMissing: self = .folderMissing
            case .volumeMissing: self = .volumeMissing
            case .wrongTarget: self = .wrongTarget
            case .reimportFailed: self = .reimportFailed
            }
        }
    }

    private static func one(_ link: SettledLink) -> String {
        let name = String(link.path.split(separator: "/").last ?? Substring(link.path))
        let undelete = "To get it back, run `shisa undelete \(ShellText.pathWord(link.path) ?? link.fileID)`."
        return switch link.outcome {
        case .removed:
            "You removed \(name), so Shisa marked it deleted. The encrypted copy stays. \(undelete)"
        case .trashed:
            "You moved \(name) to the Trash, so Shisa marked it deleted. The encrypted copy stays. \(undelete)"
        case .reimported:
            "A tool rewrote \(name). Shisa protected the new content and kept the old content."
        case .revived:
            "A new file took the place of the deleted file \(name). Shisa protected it and kept the old content."
        case .reimportDeclined:
            "You did not approve the new content of \(name). The plain file is still there. "
                + (ShellText.pathWord(link.path).map { "Run `shisa protect \($0)` to protect it." } ?? "Run `shisa status` for what to do.")
        case .folderMissing:
            "The folder that holds \(name) is missing. Shisa keeps the file. Run `shisa status` for what to do."
        case .volumeMissing:
            "The volume that holds \(name) is not mounted. Shisa keeps the file. Run `shisa status` for what to do."
        case .wrongTarget:
            "Another link now uses the path of \(name). Shisa keeps the file. Run `shisa status` for what to do."
        case .reimportFailed(let reason):
            "A tool rewrote \(name), but Shisa could not protect the new content: \(reason). The plain file is still there."
        }
    }

    private static func many(_ kind: Kind, count: Int) -> String {
        switch kind {
        case .removed:
            "You removed \(count) protected files, so Shisa marked them deleted. The encrypted copies stay. Run `shisa list` to see them."
        case .trashed:
            "You moved \(count) protected files to the Trash, so Shisa marked them deleted. The encrypted copies stay. "
                + "Run `shisa list` to see them."
        case .reimported:
            "Tools rewrote \(count) protected files. Shisa protected the new content and kept the old content."
        case .revived:
            "New files took the place of \(count) deleted files. Shisa protected them and kept the old content."
        case .reimportDeclined:
            "You did not approve the new content of \(count) protected files. The plain files are still there. "
                + "Run `shisa status` for what to do."
        case .folderMissing:
            "The folders that hold \(count) protected files are missing. Shisa keeps the files. Run `shisa status` for what to do."
        case .volumeMissing:
            "The volumes that hold \(count) protected files are not mounted. Shisa keeps the files. Run `shisa status` for what to do."
        case .wrongTarget:
            "Other links now use the paths of \(count) protected files. Shisa keeps the files. Run `shisa status` for what to do."
        case .reimportFailed:
            "Tools rewrote \(count) protected files, but Shisa could not protect the new content. The plain files are still there. "
                + "Run `shisa status` for details."
        }
    }
}
