import Darwin
import Dispatch
import Foundation
import ShisaCore
import Synchronization

package struct ControlFailure: Error, Equatable {
    package let code: ControlErrorCode
    package let message: String
    package let check: CheckReference?

    package init(_ code: ControlErrorCode, _ message: String, check: CheckReference? = nil) {
        self.check = check
        self.code = code
        self.message = message
    }
}

struct ScreenLocked: Error {}

/// Executes control requests against the daemon's state (spec 4.11). Nothing here decrypts without going through
/// the `Unlocker`: every path to plaintext starts with `requireApproval`.
package final class ControlHandler: ControlRequestHandling {
    static let promptTimeout: TimeInterval = 60
    static let leasePollInterval: TimeInterval = 0.25

    let paths: VaultPaths
    let trash: TrashLocator
    package let backups: VaultBackups
    let store: VaultStore
    let volume: VaultVolume
    let grants: GrantTable
    private let gate: Gate
    let unlocker: any Unlocker
    let audit: AuditLog
    private let mounted: @Sendable () -> Bool
    private let fileSystemOff: @Sendable () -> Bool
    private let log: @Sendable (String) -> Void
    private let checks: @Sendable () -> [CheckResult]
    private let moduleCopyCheck: (@Sendable () -> RuntimeCheck)?
    private let holdReasons: @Sendable () -> [String]
    private let initializer: VaultInitializer?
    private let vaultClosed: @Sendable () -> Void
    private let vaultReplaced: @Sendable () -> Void
    private let config: Mutex<Config>
    let mutation = NSLock()
    let intakeState = Mutex(FolderIntakeState())
    let linkMemory = Mutex(LinkMemory())
    private let folderObservers = Mutex<[@Sendable () -> Void]>([])
    private let linkObservers = Mutex<[@Sendable () -> Void]>([])

    /// After new keys for an empty vault closed the store, `vaultClosed` is called before the reply goes out and before a
    /// waiting change goes on, and `vaultReplaced` after the reply was sent.
    package init(
        paths: VaultPaths,
        store: VaultStore,
        volume: VaultVolume,
        grants: GrantTable,
        gate: Gate,
        unlocker: any Unlocker,
        audit: AuditLog,
        config: Config,
        mounted: @escaping @Sendable () -> Bool,
        fileSystemOff: @escaping @Sendable () -> Bool = { false },
        log: @escaping @Sendable (String) -> Void = { _ in },
        checks: @escaping @Sendable () -> [CheckResult] = { [] },
        moduleCopyCheck: (@Sendable () -> RuntimeCheck)? = nil,
        holdReasons: @escaping @Sendable () -> [String] = { [] },
        initializer: VaultInitializer? = nil,
        vaultClosed: @escaping @Sendable () -> Void = {},
        vaultReplaced: @escaping @Sendable () -> Void = {},
        trash: TrashLocator? = nil
    ) {
        self.paths = paths
        self.trash = trash ?? TrashLocator(home: paths.home)
        self.store = store
        backups = VaultBackups(database: store.database, paths: paths, audit: audit)
        self.volume = volume
        self.grants = grants
        self.gate = gate
        self.unlocker = unlocker
        self.audit = audit
        self.config = Mutex(config)
        self.mounted = mounted
        self.fileSystemOff = fileSystemOff
        self.log = log
        self.checks = checks
        self.moduleCopyCheck = moduleCopyCheck
        self.holdReasons = holdReasons
        self.initializer = initializer
        self.vaultClosed = vaultClosed
        self.vaultReplaced = vaultReplaced
        store.database.bind(grants: grants, recordEnd: { [weak volume] ended in
            Self.recordEnd(ended, audit: audit, volume: volume)
        }, checkpointFailed: { log("vault checkpoint failed after commit: \($0)") })
    }

    var currentConfig: Config { config.withLock { $0 } }

    package var linkCheckSeconds: Int { config.withLock(\.linkCheckSeconds) }

    package func reload() throws {
        mutation.lock()
        defer { mutation.unlock() }

        do {
            let newConfig = try Config.load(from: paths.configFile)
            try refreshCatalog()
            gate.updateSettings(GateSettings(config: newConfig))
            grants.setCoolOffSeconds(newConfig.denyCooloffSeconds)
            config.withLock { $0 = newConfig }
            log("reloaded settings and file list")
        } catch {
            log("reload failed, keeping the previous settings: \(error)")
            throw ControlFailure(.failure, "Shisa could not reload its settings.")
        }
    }

    /// Calls `action` after a watched folder is added or removed.
    package func observeFolderChanges(_ action: @escaping @Sendable () -> Void) {
        folderObservers.withLock { $0.append(action) }
    }

    func foldersChanged() {
        for action in folderObservers.withLock({ $0 }) { action() }
    }

    /// Calls `action` after any change to the catalog, so link watches follow new, moved and removed links.
    package func observeLinkChanges(_ action: @escaping @Sendable () -> Void) {
        linkObservers.withLock { $0.append(action) }
    }

    package func handle(_ request: ControlRequest, peer: any ControlPeer) {
        switch request {
        case .backup(let action):
            peer.send(respond {
                let prompt: String
                switch action {
                case .enable(let path, _, let policy):
                    prompt = "save encrypted vault backups to \(path) every \(policy.intervalHours) h and keep the last \(policy.retentionCount)"
                case .configure(let policy):
                    prompt = "check for a new backup every \(policy.intervalHours) h and keep the last \(policy.retentionCount)"
                case .disable:
                    prompt = "turn off automatic backups"
                case .now, .list, .status:
                    return .backup(try backups.perform(action))
                }
                try requireApproval([], reason: .backupSettings(prompt), seconds: 0, source: "backup", peer: peer)
                return .backup(try backups.perform(action))
            })
        case .status:
            let catalog = volume.catalog
            let moduleCheck = moduleCopyCheck?()
            var report = StatusReport(
                mounted: mounted(), fileSystemOff: fileSystemOff(), gateMode: gate.settings.mode, grants: grants.liveGrants(),
                problems: LinkCheck.problems(catalog, paths: paths), checks: checks() + [moduleCheck?.result].compactMap { $0 },
                missingFolders: catalog.folders.filter { !FolderRules.isFolder(paths.expand($0.path)) }.map(\.path),
                skippedFiles: intakeState.withLock { $0.skips }, groups: GroupInfo.all(in: catalog),
                holdReasons: holdReasons()
            )
            if let moduleCheck, moduleCheck.blocksMount { report.nativeCheck = moduleCheck }
            peer.send(.status(report))
        case .list:
            let catalog = volume.catalog
            peer.send(.list(catalog.files.map { file in
                ListItem(entry: FileEntry(file: file, links: catalog.links(of: file.id)), readableUntil: grants.info(file.id)?.until,
                         versions: catalog.versions(of: file.id))
            }, folders: catalog.folders, groups: GroupInfo.all(in: catalog)))
        case .protect(let path, let groups, let content):
            peer.send(respond(source: path) { try protect(path: path, groups: try validGroups(groups), content: content, peer: peer) })
        case .update(let path, let content):
            peer.send(respond { try update(path: path, content: content, peer: peer) })
        case .protectFolder(let path, let groups):
            peer.send(respond(source: path) { try protectFolder(path: path, groups: try validGroups(groups), peer: peer) })
        case .delete(let target):
            peer.send(respond { try delete(target, peer: peer) })
        case .undelete(let target):
            peer.send(respond { try undelete(target, peer: peer) })
        case .purge(let fileIDs, let allDeleted):
            peer.send(respond { try purge(fileIDs: fileIDs, allDeleted: allDeleted, peer: peer) })
        case .purgeVersions(let fileIDs):
            peer.send(respond { try purgeVersions(fileIDs: fileIDs, peer: peer) })
        case .unprotect(let selection):
            peer.send(respond { try unprotect(selection, peer: peer) })
        case .approve(let selection, let seconds, let endOnLock):
            peer.send(respond { try approve(selection, seconds: seconds, endOnLock: endOnLock, peer: peer) })
        case .lease(let selection, let seconds, let endOnLock, let command):
            lease(selection, seconds: seconds, endOnLock: endOnLock, command: command, peer: peer)
        case .lock:
            let ended = grants.endAll(reason: .lock)
            ended.forEach(recordEnd)
            audit.record(.lock, ["grants": .number(Double(ended.count))])
            peer.send(.ok)
        case .reload:
            peer.send(respond {
                try reload()
                return .ok
            })
        case .initialize(let replaceKeys):
            peer.send(respond { try initialize(replaceKeys: replaceKeys, peer: peer) })
            if store.database.isClosed { vaultReplaced() }
        case .groupList:
            peer.send(.groups(GroupInfo.all(in: volume.catalog)))
        case .groupAdd(let group, let paths):
            peer.send(respond { try addFiles(paths, toGroup: group, peer: peer) })
        case .groupRemove(let group, let paths):
            peer.send(respond { try removeFiles(paths, fromGroup: group, peer: peer) })
        case .groupDelete(let group):
            peer.send(respond { try deleteGroup(group, peer: peer) })
        case .groupSet(let group, let unlockTogether):
            peer.send(respond { try setUnlockTogether(unlockTogether, group: group, peer: peer) })
        case .subscribe, .shown:
            peer.send(.error(code: .usage, message: "the request \(request.operation.rawValue) does not belong to the vault"))
        }
    }

    /// Makes new keys for a vault that exists, only when it has no entry. Without the prompt any program of the user could
    /// replace the keys of an empty vault, and the recovery key that the user stored would open nothing.
    private func initialize(replaceKeys: Bool, peer: any ControlPeer) throws -> ControlResponse {
        guard replaceKeys, let initializer else { throw ControlFailure(.exists, VaultInitializer.vaultExistsMessage(paths)) }
        let refusal = ControlFailure(.exists, peer.role == .app ? "This vault has files. A new recovery key needs the CLI."
            : VaultInitializer.vaultExistsMessage(paths))
        guard try store.database.hasNoEntry() else { throw refusal }
        try requireApproval([], reason: .replaceEmptyVault, seconds: 0, source: "init", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        guard try store.database.hasNoEntry() else { throw refusal }
        defer { if store.database.isClosed { vaultClosed() } }
        let recoveryKey = try initializer.replace(store.database)
        audit.record(.initialize, ["replaced": .bool(true)])
        return .initialized(recoveryKey: recoveryKey)
    }

    func respond(source: String? = nil, _ body: () throws -> ControlResponse) -> ControlResponse {
        do {
            return try body()
        } catch {
            if let source, case FileIOError.posix(_, let path, ENOENT) = error,
               paths.expand(source).standardizedFileURL.path(percentEncoded: false) == path {
                return .error(code: .notFound, message: "No file or folder exists at \(paths.tildePath(URL(filePath: path))).")
            }
            return errorResponse(error)
        }
    }

    func errorResponse(_ error: any Error) -> ControlResponse {
        let failure = controlFailure(error)
        return .error(code: failure.code, message: failure.message, check: failure.check)
    }

    func controlFailure(_ error: any Error) -> ControlFailure {
        switch error {
        case is ScreenLocked:
            ControlFailure(.denied, "the screen is locked")
        case let error as BackupFailure:
            ControlFailure(.failure, error.rawValue)
        case let failure as ControlFailure:
            failure
        case let error as VaultStoreError:
            ControlFailure(Self.code(for: error), describeVaultError(error))
        case VaultDatabaseError.integrity, VaultDatabaseError.malformedRow:
            ControlFailure(.failure, describeVaultError(error), check: CheckReference(.integrity))
        case let error as VaultDatabaseError:
            ControlFailure(Self.code(for: error), describeVaultError(error))
        case let error as GroupNameError:
            ControlFailure(.usage, error.description)
        case FileIOError.posix:
            ControlFailure(.failure, "The file operation failed.")
        case FileIOError.tooLarge(let path):
            ControlFailure(.usage, describeVaultError(VaultStoreError.tooLarge(paths.tildePath(URL(filePath: path)))))
        default:
            ControlFailure(.failure, describeVaultError(error))
        }
    }

    private static func code(for error: VaultStoreError) -> ControlErrorCode {
        switch error {
        case .alreadyProtected: .exists
        case .notProtected: .notFound
        case .alreadyWatched: .exists
        case .notWatched: .notFound
        case .pathTaken: .exists
        case .folderMissing: .notFound
        case .notRegularFile, .tooLarge, .onMount, .fileDeleted, .fileActive, .noLink, .notFolder, .folderIsLink,
             .folderNotAllowed, .hardLinked: .usage
        case .fileChanged, .verificationFailed: .failure
        }
    }

    private static func code(for error: VaultDatabaseError) -> ControlErrorCode {
        switch error {
        case .fileNotFound: .notFound
        case .fileActive, .fileDeleted: .usage
        default: .failure
        }
    }

    func refreshCatalog() throws {
        for id in volume.replaceCatalog(try store.database.catalog()) {
            grants.end(id, reason: .deleted).forEach(recordEnd)
        }
        for action in linkObservers.withLock({ $0 }) { action() }
    }

    func loadDocument(_ id: String) throws -> StoreDocument {
        try store.database.document(fileID: id)
    }

    func recordEnd(_ ended: EndedGrant) {
        Self.recordEnd(ended, audit: audit, volume: volume)
    }

    private static func recordEnd(_ ended: EndedGrant, audit: AuditLog, volume: VaultVolume?) {
        audit.record(.grantEnd, file: volume?.catalog.displayPath(fileID: ended.fileID),
                     ["reason": .string(ended.reason.rawValue), "source": .string(ended.source.rawValue)])
    }
}
