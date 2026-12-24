import Foundation

public enum FetchResult: Sendable, Equatable {
    case found(Data)
    case notFound
    case failed(String)
}

/// Gets manifests from the release host: `manifests/build-<build>.json` and `manifests/<sha256>.json`.
public protocol ManifestFetcher {
    func manifest(forBuild build: String) -> FetchResult
    func manifest(forHash hash: String) -> FetchResult
}

/// The build and the security epoch from an `Info.plist`.
public struct InstalledBuild: Sendable, Equatable {
    public let build: Int
    public let epoch: Int
    public let feeds: ReleaseFeeds?

    public init(build: Int, epoch: Int) {
        self.build = build
        self.epoch = epoch
        feeds = nil
    }

    public init(infoPlist url: URL) throws {
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw ManifestError.keys("cannot read \(url.path)") }
        try self.init(info: info)
    }

    public init(info: [String: Any]) throws {
        guard let build = (info["CFBundleVersion"] as? String).flatMap(Int.init) else {
            throw ManifestError.field("CFBundleVersion of the installed app")
        }
        guard let epoch = (info["ShisaSecurityEpoch"] as? String).flatMap(Int.init) else {
            throw ManifestError.field("ShisaSecurityEpoch of the installed app")
        }
        self.build = build
        self.epoch = epoch
        feeds = try ReleaseFeeds(info: info)
    }
}

/// The last manifest that this user's app accepted, and the manifest key in effect at it. Stored as
/// `last-accepted-manifest.json`.
public struct TrustedManifest: Sendable, Equatable, Codable {
    public let hash: String
    public let build: Int
    public let keys: ManifestPublicKeys
    public let epoch: Int?
    public let feed: ReleaseFeed?

    public init(hash: String, build: Int, keys: ManifestPublicKeys, epoch: Int? = nil, feed: ReleaseFeed? = nil) {
        self.hash = hash
        self.build = build
        self.keys = keys
        self.epoch = epoch
        self.feed = feed
    }
}

/// The values of a Sparkle appcast item that the gate compares with the manifest.
public struct GateItem: Sendable, Hashable {
    public let version: String
    public let edSignature: String?
    public let length: UInt64

    public init(version: String, edSignature: String?, length: UInt64) {
        self.version = version
        self.edSignature = edSignature
        self.length = length
    }
}

public struct AcceptedUpdate: Sendable, Equatable {
    public let manifest: ReleaseManifest
    public let keys: ManifestPublicKeys
}

public struct SkippedItem: Sendable, Equatable {
    public let item: GateItem
    public let refusal: UpdateRefusal
}

/// The result of `UpdateGate.choose`. `skipped` lists the newer items whose epoch is too new for this Mac.
public enum GateChoice: Sendable, Equatable {
    case accepted(item: GateItem, AcceptedUpdate, skipped: [SkippedItem])
    case refused(item: GateItem, UpdateRefusal, skipped: [SkippedItem])
    case nothing(skipped: [SkippedItem])
}

/// The update gate of install spec 12.3, as pure functions over a fetcher.
public enum UpdateGate {
    public static let maxChainSteps = 64

    public static func decide(
        item: GateItem, installed: InstalledBuild, trusted: TrustedManifest?, recovery: ManifestPublicKeys,
        fetcher: ManifestFetcher, destination: ReleaseFeed? = nil
    ) -> Result<AcceptedUpdate, UpdateRefusal> {
        do {
            return .success(try check(item: item, installed: installed, trusted: trusted, recovery: recovery,
                                      fetcher: fetcher, destination: destination ?? installed.feeds?.installed))
        } catch {
            return .failure(error)
        }
    }

    static func check(
        item: GateItem, installed: InstalledBuild, trusted: TrustedManifest?, recovery: ManifestPublicKeys,
        fetcher: ManifestFetcher, destination: ReleaseFeed?
    ) throws(UpdateRefusal) -> AcceptedUpdate {
        guard let trusted else { throw UpdateRefusal.notTrustedYet }
        if let feeds = installed.feeds {
            guard trusted.build == installed.build, trusted.epoch == installed.epoch, trusted.feed == feeds.installed else {
                throw .notTrustedYet
            }
            guard let destination, feeds[destination.channel] == destination else { throw .requestChanged }
        }
        let manifest = try parse(fetch(fetcher.manifest(forBuild: item.version), build: item.version))
        guard String(manifest.build) == item.version else {
            throw UpdateRefusal.buildDiffersFromItem(manifest: manifest.build, item: item.version)
        }
        guard manifest.build > installed.build else {
            throw UpdateRefusal.buildNotHigher(manifest: manifest.build, installed: installed.build)
        }
        guard manifest.epoch >= installed.epoch else {
            throw UpdateRefusal.epochLower(manifest: manifest.epoch, installed: installed.epoch)
        }
        let tooNew = epochTooNew(manifest, installed: installed)
        guard manifest.edSignature == item.edSignature else { throw UpdateRefusal.edSignatureDiffers }
        guard UInt64(manifest.pkgSize) == item.length else {
            throw UpdateRefusal.sizeDiffers(manifest: manifest.pkgSize, item: item.length)
        }
        if let destination { try checkFeed(manifest, expected: destination) }
        if destination == nil, manifest.channel != nil { throw .notTrustedYet }
        let keys = try verifyChain(from: manifest, to: trusted, recovery: recovery, fetcher: fetcher)
        if let tooNew { throw tooNew }
        return AcceptedUpdate(manifest: manifest, keys: keys)
    }

    static func epochTooNew(_ manifest: ReleaseManifest, installed: InstalledBuild) -> UpdateRefusal? {
        if manifest.epoch > installed.epoch, manifest.epoch - installed.epoch > 1 {
            return .epochSkipped(manifest: manifest.epoch, installed: installed.epoch)
        }
        if manifest.minEpoch > installed.epoch {
            return .minEpochAboveInstalled(minEpoch: manifest.minEpoch, installed: installed.epoch)
        }
        return nil
    }

    /// The gate choice of 12.3: the items above the installed build, from the newest down. An item refused only
    /// because its epoch is too new for this Mac is skipped; any other refusal stops the search, so a bad newest
    /// release is never hidden by an older one. `decide` is called at most once per item, in that order.
    public static func choose(
        items: [GateItem], installed: InstalledBuild, decide: (GateItem) -> Result<AcceptedUpdate, UpdateRefusal>
    ) -> GateChoice {
        let candidates = items
            .compactMap { item in Int(item.version).map { (item, $0) } }
            .filter { $0.1 > installed.build }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        var skipped: [SkippedItem] = []
        for item in candidates {
            switch decide(item) {
            case .success(let accepted):
                return .accepted(item: item, accepted, skipped: skipped)
            case .failure(let refusal) where refusal.isEpochTooNew:
                skipped.append(SkippedItem(item: item, refusal: refusal))
            case .failure(let refusal):
                return .refused(item: item, refusal, skipped: skipped)
            }
        }
        return .nothing(skipped: skipped)
    }

    /// Checks a signed path from the trusted hash to the candidate and returns the candidate's key.
    public static func verifyChain(
        from manifest: ReleaseManifest, to trusted: TrustedManifest, recovery: ManifestPublicKeys,
        fetcher: ManifestFetcher
    ) throws(UpdateRefusal) -> ManifestPublicKeys {
        var chain = ManifestChain(candidate: manifest.hash, trusted: trusted, recovery: recovery, fetcher: fetcher)
        return try chain.verify(manifest)
    }

    /// D7: the first trusted manifest of a build is the host's manifest for this build, signed by the build's own
    /// key, with the same build and epoch. It is the anchor of the build's chain: it replaces a state for an older
    /// build, also when that state is on another chain (`TrustStore.establish`).
    public static func firstTrust(
        own: InstalledBuild, keys: BuiltInKeys, fetcher: ManifestFetcher
    ) -> Result<TrustedManifest, UpdateRefusal> {
        do {
            let manifest = try parse(fetch(fetcher.manifest(forBuild: String(own.build)), build: String(own.build)))
            return .success(try ownManifest(manifest, own: own, keys: keys))
        } catch {
            return .failure(error)
        }
    }

    /// The pending manifest at the first start of a new build: it becomes the last accepted manifest when it is
    /// for this build and signed by this build's key.
    public static func commitPending(_ data: Data, own: InstalledBuild, keys: BuiltInKeys) -> Result<TrustedManifest, UpdateRefusal> {
        do {
            return .success(try ownManifest(try parse(data), own: own, keys: keys))
        } catch {
            return .failure(error)
        }
    }

    static func ownManifest(_ manifest: ReleaseManifest, own: InstalledBuild, keys: BuiltInKeys) throws(UpdateRefusal) -> TrustedManifest {
        guard manifest.build == own.build else {
            throw UpdateRefusal.notThisBuild(manifest: manifest.build, own: own.build)
        }
        guard manifest.epoch == own.epoch else {
            throw UpdateRefusal.notThisEpoch(manifest: manifest.epoch, own: own.epoch)
        }
        if let feeds = own.feeds, !(feeds.allowsLegacyManifest && manifest.isLegacy) {
            try checkFeed(manifest, expected: feeds.installed)
        }
        if own.feeds == nil, manifest.channel != nil { throw .notTrustedYet }
        do {
            try manifest.verifyAnchored(own: keys.manifest)
        } catch {
            throw UpdateRefusal.manifest(error)
        }
        return TrustedManifest(hash: manifest.hash, build: manifest.build, keys: keys.manifest,
                               epoch: own.feeds.map { _ in own.epoch }, feed: own.feeds?.installed)
    }

    static func checkFeed(_ manifest: ReleaseManifest, expected: ReleaseFeed) throws(UpdateRefusal) {
        guard manifest.channel == expected.channel, manifest.feedID == expected.identity else {
            throw .wrongFeed(channel: expected.channel)
        }
    }

    static func fetch(_ result: FetchResult, build: String) throws(UpdateRefusal) -> Data {
        switch result {
        case .found(let data): data
        case .notFound: throw UpdateRefusal.manifestMissing(build: build)
        case .failed(let reason): throw UpdateRefusal.manifestUnavailable(build: build, reason: reason)
        }
    }

    static func parse(_ data: Data) throws(UpdateRefusal) -> ReleaseManifest {
        do {
            return try ReleaseManifest(data: data)
        } catch {
            throw UpdateRefusal.manifest(error)
        }
    }
}

private struct ManifestChain {
    let candidate: String
    let trusted: TrustedManifest
    let recovery: ManifestPublicKeys
    let fetcher: ManifestFetcher

    private var manifests: [String: ReleaseManifest] = [:]
    private var waitingChildren: [String: [String]] = [:]
    private var verified: [String: ManifestPublicKeys]
    private var scheduled: Set<String>
    private var pending: [(hash: String, distance: Int)] = []
    private var firstFailure: UpdateRefusal?

    init(candidate: String, trusted: TrustedManifest, recovery: ManifestPublicKeys, fetcher: ManifestFetcher) {
        self.candidate = candidate
        self.trusted = trusted
        self.recovery = recovery
        self.fetcher = fetcher
        verified = [trusted.hash: trusted.keys]
        scheduled = [candidate, trusted.hash]
    }

    mutating func verify(_ manifest: ReleaseManifest) throws(UpdateRefusal) -> ManifestPublicKeys {
        guard candidate != trusted.hash else {
            throw .buildNotHigher(manifest: manifest.build, installed: trusted.build)
        }
        discover(manifest, hash: candidate, distance: 0)
        var next = 0
        while verified[candidate] == nil, next < pending.count {
            guard next < UpdateGate.maxChainSteps else { throw .chainTooLong(limit: UpdateGate.maxChainSteps) }
            let (hash, distance) = pending[next]
            next += 1
            do {
                let parent = try fetch(hash)
                discover(parent, hash: hash, distance: distance)
            } catch {
                refuse(error)
            }
        }
        guard let keys = verified[candidate] else {
            throw firstFailure ?? .chainEnds(steps: 0, lastAccepted: trusted.hash)
        }
        return keys
    }

    private func fetch(_ hash: String) throws(UpdateRefusal) -> ReleaseManifest {
        guard case .found(let data) = fetcher.manifest(forHash: hash) else { throw .chainManifestMissing(hash: hash) }
        let manifest: ReleaseManifest
        do {
            manifest = try ReleaseManifest(data: data)
        } catch {
            throw .chainLinkInvalid(hash: hash, error)
        }
        guard manifest.hash == hash else { throw .chainHashMismatch(hash: hash) }
        return manifest
    }

    private mutating func discover(_ manifest: ReleaseManifest, hash: String, distance: Int) {
        manifests[hash] = manifest
        guard !manifest.parents.isEmpty, hash == candidate || manifest.build > trusted.build else {
            refuse(.chainEnds(steps: distance, lastAccepted: trusted.hash))
            return
        }
        for parent in manifest.parents {
            if let keys = verified[parent] {
                authorize(hash, after: parent, with: keys)
                if verified[hash] != nil { return }
            } else {
                waitingChildren[parent, default: []].append(hash)
                if scheduled.insert(parent).inserted { pending.append((parent, distance + 1)) }
            }
        }
    }

    private mutating func authorize(_ hash: String, after parent: String, with keys: ManifestPublicKeys) {
        guard verified[hash] == nil, let manifest = manifests[hash] else { return }
        let parentBuild = manifests[parent]?.build ?? trusted.build
        guard manifest.build > parentBuild else {
            refuse(.chainBuildNotLower(hash: parent, parent: parentBuild, child: manifest.build))
            return
        }
        if manifest.channel != nil, let parentEpoch = manifests[parent]?.epoch ?? trusted.epoch,
           !(manifest.minEpoch <= parentEpoch && parentEpoch <= manifest.epoch && manifest.epoch - parentEpoch <= 1) {
            refuse(.chainEpochInvalid(hash: parent, parent: parentEpoch, child: manifest.epoch))
            return
        }
        do {
            let signingKeys = try manifest.signingKeys(after: keys, recovery: recovery)
            try manifest.verifySignatures(signingKeys)
            verified[hash] = signingKeys
            for child in waitingChildren.removeValue(forKey: hash) ?? [] {
                authorize(child, after: hash, with: signingKeys)
            }
        } catch {
            refuse(hash == candidate ? .manifest(error) : .chainLinkInvalid(hash: hash, error))
        }
    }

    private mutating func refuse(_ refusal: UpdateRefusal) {
        if firstFailure == nil { firstFailure = refusal }
    }
}
