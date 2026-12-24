import Foundation

/// Where a build keeps its vault. Debug and Release builds use different folders and mount points, so a Debug build
/// never touches the vault of a Release build.
public enum BuildFlavor: String, Sendable, Equatable {
    case release
    case debug

    public static var current: BuildFlavor {
        #if DEBUG
        .debug
        #else
        .release
        #endif
    }

    var folderName: String {
        self == .release ? BuildIdentity.commandName : BuildIdentity.commandName + "-debug"
    }
}

public struct VaultPaths: Sendable, Equatable {
    public let home: URL
    package let identity: BuildIdentity
    public var flavor: BuildFlavor { identity.flavor }

    public init(home: URL, flavor: BuildFlavor = .current) {
        self.init(home: home, identity: BuildIdentity(flavor: flavor))
    }

    package init(home: URL, identity: BuildIdentity) {
        self.home = home.standardizedFileURL
        self.identity = identity
    }

    private var folderName: String { identity.isContributor ? identity.base : flavor.folderName }

    public var supportDirectory: URL {
        home.appending(path: "Library/Application Support/\(folderName)", directoryHint: .isDirectory)
    }

    var eventIDDirectory: URL {
        home.appending(path: "Library/Application Support/\(folderName)-event-ids-v6", directoryHint: .isDirectory)
    }

    public var configFile: URL { supportDirectory.appending(path: "config.json") }
    public var databaseFile: URL { supportDirectory.appending(path: VaultDatabase.fileName) }

    public var mountPoint: URL {
        home.appending(path: ".\(folderName)/mnt", directoryHint: .isDirectory)
    }

    public var logDirectory: URL {
        home.appending(path: "Library/Logs/\(folderName)", directoryHint: .isDirectory)
    }

    public var auditLog: URL { logDirectory.appending(path: "audit.jsonl") }

    public func mountedFile(linkID: String, name: String) -> URL {
        mountPoint.appending(path: linkID, directoryHint: .isDirectory).appending(path: name)
    }

    /// Returns `path` in `~`-form when it lies inside the home directory, otherwise unchanged.
    public func tildePath(_ url: URL) -> String {
        let homePath = home.path(percentEncoded: false).trimmingTrailingSlash
        let path = Self.standardPath(url)
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") {
            return "~" + path.dropFirst(homePath.count)
        }
        return path
    }

    /// `standardizedFileURL` drops the `/private` of `/private/tmp` and `/private/var` only for a path that exists, so a
    /// removed file would get another path than the same file had before. The folder is standardized instead, and the
    /// name is added back.
    static func standardPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent
        guard standardized.pathComponents.count > 1, !name.isEmpty, name != "/" else {
            return standardized.path(percentEncoded: false).trimmingTrailingSlash
        }
        let folder = standardized.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false).trimmingTrailingSlash
        return folder + "/" + name
    }

    /// Expands a `~` or `~/...` path against this vault's home. Absolute paths pass through.
    public func expand(_ path: String) -> URL {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            return home.appending(path: String(path.dropFirst(2))).standardizedFileURL
        }
        return URL(filePath: path).standardizedFileURL
    }
}

extension String {
    var trimmingTrailingSlash: String {
        var s = self
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
