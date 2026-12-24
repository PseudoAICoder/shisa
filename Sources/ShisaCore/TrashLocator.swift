import Darwin
import Foundation

/// Tells whether a path is in a Trash (spec 4.4a, links that can move): the home folder's `.Trash`, iCloud Drive's
/// `.Trash`, a volume's `.Trashes/<uid>`, or the folder that macOS names as the Trash for that path.
public struct TrashLocator: Sendable {
    public let roots: [String]
    public let uid: uid_t
    private let askSystem: Bool

    /// The Trash folders of this user and the system's own answer for each path.
    public init(home: URL, uid: uid_t = getuid()) {
        let base = home.path(percentEncoded: false).trimmingTrailingSlash
        self.init(roots: [base + "/.Trash", base + "/Library/Mobile Documents/.Trash"], uid: uid, askSystem: true)
    }

    /// Only `roots` and the `.Trashes/<uid>` folder of each volume. For tests.
    public init(roots: [String], uid: uid_t = getuid()) {
        self.init(roots: roots, uid: uid, askSystem: false)
    }

    private init(roots: [String], uid: uid_t, askSystem: Bool) {
        self.roots = roots.map(\.trimmingTrailingSlash)
        self.uid = uid
        self.askSystem = askSystem
    }

    public func isInTrash(_ path: String) -> Bool {
        let folder = FolderRules.parent(of: path)
        let resolved = (Self.realPath(folder) ?? folder.trimmingTrailingSlash) + "/" + (path.split(separator: "/").last.map(String.init) ?? "")
        return trashFolders(for: folder).contains { resolved.hasPrefix($0 + "/") }
    }

    private func trashFolders(for folder: String) -> [String] {
        var folders = roots.map { Self.realPath($0) ?? $0 }
        var info = statfs()
        if statfs(folder, &info) == 0 {
            let mountPoint = withUnsafeBytes(of: &info.f_mntonname) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            folders.append((mountPoint == "/" ? "" : mountPoint) + "/.Trashes/\(uid)")
        }
        if askSystem,
           let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: URL(filePath: folder),
                                                    create: false) {
            folders.append(Self.realPath(trash.path(percentEncoded: false)) ?? trash.path(percentEncoded: false).trimmingTrailingSlash)
        }
        return folders
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved).trimmingTrailingSlash
    }
}
