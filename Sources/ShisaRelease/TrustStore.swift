import Darwin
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
    private var actionURL: URL { directory.appending(path: "update-action.json") }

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
        case reconciled(TrustedManifest)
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
        do {
            return try withLock {
                if let feeds = own.feeds {
                    return try establishChannel(own: own, feeds: feeds, keys: keys, fetcher: fetcher)
                }
                guard try action() == Action(), lastAccepted()?.feed == nil else { throw UpdateRefusal.installedTrustChanged }
                return establishLegacy(own: own, keys: keys, fetcher: fetcher)
            }
        } catch let refusal as UpdateRefusal {
            return (nil, [], refusal)
        } catch {
            return (nil, [], .storeFailed("\(error)"))
        }
    }

    private func establishLegacy(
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

    public struct SwitchRequest: Codable, Equatable, Sendable {
        public let id: UUID
        public let destination: ReleaseFeed
        public let baseHash: String
    }

    public struct Selection: Equatable, Sendable {
        public let trusted: TrustedManifest
        public let destination: ReleaseFeed
        public let request: SwitchRequest?

        func requesting(_ channel: ReleaseChannel?, own: InstalledBuild) throws -> Selection {
            guard let channel else { return self }
            guard let feeds = own.feeds else { throw UpdateRefusal.notTrustedYet }
            guard channel != feeds.installedChannel else { throw UpdateRefusal.requestChanged }
            if request?.destination.channel == channel { return self }
            let request = SwitchRequest(id: UUID(), destination: feeds[channel], baseHash: trusted.hash)
            return Selection(trusted: trusted, destination: request.destination, request: request)
        }
    }

    public struct SwitchStatus: Equatable, Sendable {
        public let installed: ReleaseFeed
        public let request: SwitchRequest?
        public let reason: String?
        public let updateInProgress: Bool
    }

    public struct Installation: Codable, Equatable, Sendable {
        public let id: UUID
        public let build: Int
        fileprivate let epoch: Int
        fileprivate let hash: String
        fileprivate let baseHash: String
        fileprivate let destination: ReleaseFeed
        fileprivate let keys: ManifestPublicKeys
        fileprivate let requestID: UUID?
        fileprivate var process: Int32

        fileprivate var active: Bool { process > 0 && (kill(process, 0) == 0 || errno == EPERM) }
    }

    private struct Action: Codable, Equatable {
        var request: SwitchRequest?
        var reason: String?
        var installation: Installation?
    }

    public func switchStatus(own: InstalledBuild) throws -> SwitchStatus {
        try withLock {
            guard let feeds = own.feeds else { throw UpdateRefusal.notTrustedYet }
            let action = try action()
            return SwitchStatus(installed: feeds.installed, request: action.request, reason: action.reason,
                                updateInProgress: action.installation?.active == true)
        }
    }

    @discardableResult
    public func requestSwitch(to channel: ReleaseChannel, own: InstalledBuild) throws -> SwitchRequest {
        try withLock {
            let current = try selectionWithoutLock(own: own)
            let state = try action()
            guard let request = try current.requesting(channel, own: own).request else { throw UpdateRefusal.requestChanged }
            if current.request == request { return request }
            guard state.installation?.active != true else { throw UpdateRefusal.updateInProgress }
            try removePending()
            try save(Action(request: request))
            return request
        }
    }

    public func cancelSwitch(own: InstalledBuild) throws {
        try withLock {
            guard try selectionWithoutLock(own: own).request != nil else { return }
            guard try action().installation?.active != true else { throw UpdateRefusal.updateInProgress }
            try removePending()
            try save(Action())
        }
    }

    public func selection(own: InstalledBuild) throws -> Selection {
        try withLock { try selectionWithoutLock(own: own) }
    }

    public func updateSwitchReason(_ reason: String?, selection: Selection) throws {
        guard let request = selection.request else { return }
        try withLock {
            var action = try action()
            guard action.request == request, try readTrusted() == selection.trusted else { throw UpdateRefusal.requestChanged }
            action.reason = reason
            try save(action)
        }
    }

    public func reserve(_ accepted: AcceptedUpdate, selection: Selection, own: InstalledBuild) throws -> Installation {
        try reserve(accepted, selection: selection, own: own, channel: nil)
    }

    func reserve(_ accepted: AcceptedUpdate, selection current: Selection, own: InstalledBuild,
                 channel: ReleaseChannel?) throws -> Installation {
        try withLock {
            guard try selectionWithoutLock(own: own) == current else { throw UpdateRefusal.requestChanged }
            let selection = try current.requesting(channel, own: own)
            let previous = try action()
            guard previous.installation?.active != true else { throw UpdateRefusal.updateInProgress }
            let manifest = accepted.manifest
            try UpdateGate.checkFeed(manifest, expected: selection.destination)
            let installation = Installation(id: UUID(), build: manifest.build, epoch: manifest.epoch,
                                            hash: manifest.hash, baseHash: selection.trusted.hash, destination: selection.destination,
                                            keys: accepted.keys, requestID: selection.request?.id, process: getpid())
            try save(Action(request: selection.request, installation: installation))
            do {
                try savePending(manifest)
            } catch {
                try save(previous)
                throw error
            }
            return installation
        }
    }

    public func authorizeInstallation(_ installation: Installation, own: InstalledBuild) throws {
        try withLock {
            let selection = try selectionWithoutLock(own: own)
            guard try action().installation?.id == installation.id, installation.baseHash == selection.trusted.hash,
                  installation.destination == selection.destination, installation.requestID == selection.request?.id,
                  let data = pending(), try UpdateGate.parse(data).hash == installation.hash else {
                throw UpdateRefusal.requestChanged
            }
        }
    }

    func verifyInstaller(_ hash: String, previous: InstalledBuild, installerPID: Int32? = nil) throws {
        guard let feeds = previous.feeds else { return }
        try withLock(create: false) {
            var action = try action()
            guard let trusted = try readTrusted(), trusted.build == previous.build, trusted.epoch == previous.epoch,
                  trusted.feed == feeds.installed, var decision = action.installation, decision.baseHash == trusted.hash,
                  decision.requestID == action.request?.id, decision.hash == hash,
                  decision.destination == (action.request?.destination ?? feeds.installed),
                  decision.destination == feeds[decision.destination.channel],
                  action.request.map({ $0.baseHash == trusted.hash }) ?? true,
                  let data = pending(), let manifest = try? UpdateGate.parse(data), manifest.hash == decision.hash,
                  decision.build == manifest.build, decision.epoch == manifest.epoch else {
                throw UpdateRefusal.requestChanged
            }
            try UpdateGate.checkFeed(manifest, expected: decision.destination)
            if let installerPID {
                guard installerPID > 1 else { throw UpdateRefusal.requestChanged }
                decision.process = installerPID
                guard decision.active else { throw UpdateRefusal.requestChanged }
                action.installation = decision
                try save(action)
            }
        }
    }

    public func releaseInstallation(_ installation: Installation, reason: String? = nil) throws {
        try withLock {
            var action = try action()
            guard action.installation?.id == installation.id else { return }
            try removePending()
            action.installation = nil
            if action.request != nil, let reason { action.reason = reason }
            try save(action)
        }
    }

    private func selectionWithoutLock(own: InstalledBuild) throws -> Selection {
        guard let feeds = own.feeds, let trusted = try readTrusted(),
              trusted.build == own.build, trusted.epoch == own.epoch, trusted.feed == feeds.installed else {
            throw UpdateRefusal.installedTrustChanged
        }
        let action = try action()
        if let request = action.request {
            guard request.baseHash == trusted.hash, request.destination.channel != feeds.installedChannel,
                  request.destination == feeds[request.destination.channel] else {
                guard action.installation?.active != true else { throw UpdateRefusal.updateInProgress }
                try removePending()
                try save(Action())
                throw UpdateRefusal.requestChanged
            }
        }
        return Selection(trusted: trusted, destination: action.request?.destination ?? feeds.installed, request: action.request)
    }

    private func establishChannel(
        own: InstalledBuild, feeds: ReleaseFeeds, keys: BuiltInKeys, fetcher: ManifestFetcher
    ) throws -> (TrustedManifest?, [Event], UpdateRefusal?) {
        let state = try action()
        guard let stored = try readTrusted() else {
            guard state == Action(), pending() == nil else { throw UpdateRefusal.installedTrustChanged }
            let trusted = try UpdateGate.firstTrust(own: own, keys: keys, fetcher: fetcher).get()
            try saveLastAccepted(trusted)
            return (trusted, [.firstTrust(trusted)], nil)
        }
        if stored.build == own.build, stored.feed == feeds.installed, stored.epoch == own.epoch, stored.keys == keys.manifest {
            if let decision = state.installation, decision.hash == stored.hash {
                try finishInstallation()
            } else if let decision = state.installation, !decision.active {
                try releaseInterruptedInstallation(state)
            }
            return (stored, [.alreadyTrusted(stored)], nil)
        }
        if stored.build == own.build, stored.feed == nil, state == Action() {
            let trusted = try UpdateGate.firstTrust(own: own, keys: keys, fetcher: fetcher).get()
            guard trusted.hash == stored.hash, trusted.keys == stored.keys else { throw UpdateRefusal.installedTrustChanged }
            try saveLastAccepted(trusted)
            return (trusted, [.alreadyTrusted(trusted)], nil)
        }
        guard stored.build < own.build else { throw UpdateRefusal.installedTrustChanged }
        if let feed = stored.feed {
            guard feed == feeds[feed.channel], stored.epoch != nil else { throw UpdateRefusal.installedTrustChanged }
        } else if feeds.installedChannel != .production {
            throw UpdateRefusal.installedTrustChanged
        }
        let decision = state.installation?.build == own.build ? state.installation : nil
        if let decision {
            guard decision.baseHash == stored.hash, decision.destination == feeds.installed,
                  (state.request?.destination ?? stored.feed) == feeds.installed,
                  state.request.map({ $0.baseHash == stored.hash }) ?? true,
                  decision.requestID == state.request?.id,
                  decision.epoch == own.epoch, decision.keys == keys.manifest else {
                throw UpdateRefusal.installedTrustChanged
            }
            if let data = pending(), let manifest = try? UpdateGate.parse(data), manifest.hash == decision.hash {
                let trusted = try UpdateGate.ownManifest(manifest, own: own, keys: keys)
                return try commit(trusted, fromPending: true)
            }
        } else if state.installation?.active == true {
            throw UpdateRefusal.updateInProgress
        }
        let manifest: ReleaseManifest
        let fromPending: Bool
        if stored.feed == nil, state.installation == nil, let data = pending(),
           let saved = try? UpdateGate.parse(data), saved.build == own.build {
            manifest = saved
            fromPending = true
        } else {
            manifest = try UpdateGate.parse(UpdateGate.fetch(fetcher.manifest(forBuild: String(own.build)), build: String(own.build)))
            fromPending = false
        }
        let trusted = try UpdateGate.ownManifest(manifest, own: own, keys: keys)
        if let decision, decision.hash != trusted.hash { throw UpdateRefusal.installedTrustChanged }
        let signingKeys = try UpdateGate.verifyChain(from: manifest, to: stored, recovery: keys.recovery, fetcher: fetcher)
        guard signingKeys == keys.manifest else { throw UpdateRefusal.installedTrustChanged }
        if let oldEpoch = stored.epoch {
            guard own.epoch >= oldEpoch else { throw UpdateRefusal.epochLower(manifest: own.epoch, installed: oldEpoch) }
            if let reason = UpdateGate.epochTooNew(manifest, installed: InstalledBuild(build: stored.build, epoch: oldEpoch)) {
                throw reason
            }
        }
        return try commit(trusted, fromPending: fromPending)
    }

    private func commit(_ trusted: TrustedManifest, fromPending: Bool) throws -> (TrustedManifest?, [Event], UpdateRefusal?) {
        try saveLastAccepted(trusted)
        try finishInstallation()
        return (trusted, [fromPending ? .pendingCommitted(trusted) : .reconciled(trusted)], nil)
    }

    private func finishInstallation() throws {
        try removePending()
        try save(Action())
    }

    private func releaseInterruptedInstallation(_ state: Action) throws {
        try removePending()
        var interrupted = state
        interrupted.installation = nil
        if interrupted.request != nil {
            interrupted.reason = "The update stopped before installation. You can retry or cancel the switch."
        }
        try save(interrupted)
    }

    private func readTrusted() throws -> TrustedManifest? { try read(TrustedManifest.self, at: lastAcceptedURL) }
    private func action() throws -> Action { try read(Action.self, at: actionURL) ?? Action() }

    private func read<Value: Decodable>(_ type: Value.Type, at url: URL) throws -> Value? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
        return try JSONDecoder().decode(type, from: data)
    }

    private func save(_ action: Action) throws {
        try write(try JSONEncoder().encode(action), to: actionURL)
    }

    private func withLock<Value>(create: Bool = true, _ perform: () throws -> Value) throws -> Value {
        if create { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT : 0)
        let lock = open(directory.appending(path: "update.lock").path, flags, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw UpdateRefusal.updateInProgress }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try perform()
    }
}
