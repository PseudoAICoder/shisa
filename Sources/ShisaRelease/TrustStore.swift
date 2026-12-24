import Foundation

/// The app's update state in `~/Library/Application Support/<app id>/` (install spec 12.3):
/// `last-accepted-manifest.json` and `pending-manifest.json`.
public struct TrustStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public init(appID: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.init(directory: home.appending(path: "Library/Application Support/\(appID)"))
    }

    public var lastAcceptedURL: URL { directory.appending(path: "last-accepted-manifest.json") }
    public var pendingURL: URL { directory.appending(path: "pending-manifest.json") }

    public func lastAccepted() -> TrustedManifest? {
        guard let data = try? Data(contentsOf: lastAcceptedURL) else { return nil }
        return try? JSONDecoder().decode(TrustedManifest.self, from: data)
    }

    public func saveLastAccepted(_ trusted: TrustedManifest) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try write(try encoder.encode(trusted), to: lastAcceptedURL)
    }

    public func pending() -> Data? { try? Data(contentsOf: pendingURL) }

    public func savePending(_ manifest: ReleaseManifest) throws {
        try write(manifest.canonical, to: pendingURL)
    }

    public func removePending() throws {
        if FileManager.default.fileExists(atPath: pendingURL.path) {
            try FileManager.default.removeItem(at: pendingURL)
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public enum Event: Sendable, Equatable {
        case pendingCommitted(TrustedManifest)
        case pendingKept(UpdateRefusal)
        case firstTrust(TrustedManifest)
        case alreadyTrusted(TrustedManifest)
        case newerTrusted(TrustedManifest)
        case olderReplaced(TrustedManifest)
    }

    /// The start of a build: commit a pending manifest for this build, else keep the stored state when it is for this
    /// build or a newer one, else D7 (first trust of this build's own manifest). D7 replaces a stored state for an
    /// older build and does not need a chain to it: the installed build's own manifest, signed by its built-in key,
    /// is the anchor, so a state left from another chain is never kept. A failure means update checks stay off.
    public func establish(
        own: InstalledBuild, keys: BuiltInKeys, fetcher: ManifestFetcher
    ) -> (trusted: TrustedManifest?, events: [Event], refusal: UpdateRefusal?) {
        var events: [Event] = []
        if let data = pending() {
            switch UpdateGate.commitPending(data, own: own, keys: keys) {
            case .success(let trusted):
                do {
                    try saveLastAccepted(trusted)
                    try removePending()
                    events.append(.pendingCommitted(trusted))
                    return (trusted, events, nil)
                } catch {
                    events.append(.pendingKept(.storeFailed("\(error)")))
                }
            case .failure(let refusal):
                events.append(.pendingKept(refusal))
            }
        }
        let stored = lastAccepted()
        if let stored, stored.build == own.build {
            events.append(.alreadyTrusted(stored))
            return (stored, events, nil)
        }
        if let stored, stored.build > own.build {
            events.append(.newerTrusted(stored))
            return (stored, events, nil)
        }
        switch UpdateGate.firstTrust(own: own, keys: keys, fetcher: fetcher) {
        case .success(let trusted):
            do {
                try saveLastAccepted(trusted)
            } catch {
                return (nil, events, .storeFailed("\(error)"))
            }
            if let stored { events.append(.olderReplaced(stored)) }
            events.append(.firstTrust(trusted))
            return (trusted, events, nil)
        case .failure(let refusal):
            return (nil, events, refusal)
        }
    }
}
