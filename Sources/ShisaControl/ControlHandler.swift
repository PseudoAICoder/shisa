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

private final class UnlockBox: Sendable {
    let outcome = Mutex<UnlockOutcome?>(nil)
    let done = DispatchSemaphore(value: 0)
}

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
    }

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

    private func foldersChanged() {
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

    private func errorResponse(_ error: any Error) -> ControlResponse {
        let failure = controlFailure(error)
        return .error(code: failure.code, message: failure.message, check: failure.check)
    }

    private func controlFailure(_ error: any Error) -> ControlFailure {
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

    private func loadDocument(_ id: String) throws -> StoreDocument {
        try store.database.document(fileID: id)
    }

    func recordEnd(_ ended: EndedGrant) {
        audit.record(.grantEnd, file: volume.catalog.displayPath(fileID: ended.fileID),
                     ["reason": .string(ended.reason.rawValue), "source": .string(ended.source.rawValue)])
    }

    struct Target {
        let file: VaultFile
        let link: VaultLink?
        let path: String

        var reference: FileRef { FileRef(id: file.id, path: path, groups: file.groups) }
    }

    func target(_ file: VaultFile, link: VaultLink?) -> Target {
        let path = link.map { LinkLocator(paths: paths).currentPath($0, name: file.name) } ?? file.name
        return Target(file: file, link: link, path: path)
    }

    private func linkAt(_ path: String, in catalog: VaultCatalog) -> VaultLink? {
        let tilde = paths.tildePath(paths.expand(path))
        if let stored = catalog.link(path: tilde) { return stored }
        let locator = LinkLocator(paths: paths)
        return catalog.links.first { link in
            catalog.file(id: link.fileID).map { locator.currentPath(link, name: $0.name) == tilde } ?? false
        }
    }

    func folderPath(_ path: String) -> String {
        paths.tildePath(paths.expand(path))
    }

    func resolve(_ selection: FileSelection) throws -> [Target] {
        let chosen = try select(selection, requireFolderFiles: true)
        guard !chosen.isEmpty else { throw ControlFailure(.notFound, "no protected files match") }
        return chosen
    }

    func select(_ selection: FileSelection, requireFolderFiles: Bool) throws -> [Target] {
        let catalog = volume.catalog
        let active = catalog.files.filter { $0.state == .active }
        var chosen: [Target] = []
        func take(_ file: VaultFile, _ link: VaultLink?) {
            if !chosen.contains(where: { $0.file.id == file.id }) { chosen.append(target(file, link: link)) }
        }
        if selection.all {
            for file in active { take(file, catalog.links(of: file.id).first) }
        }
        for path in selection.paths {
            let tilde = paths.tildePath(paths.expand(path))
            guard let link = linkAt(path, in: catalog), let file = active.first(where: { $0.id == link.fileID }) else {
                throw ControlFailure(.notFound, "\(tilde) is not protected")
            }
            take(file, link)
        }
        for group in selection.groups {
            try GroupName.validate(group)
            let members = active.filter { $0.groups.contains(group) }
            guard !members.isEmpty else { throw ControlFailure(.notFound, "no protected file is in group \(GroupName.display(group))") }
            for file in members { take(file, catalog.links(of: file.id).first) }
        }
        let locator = LinkLocator(paths: paths)
        for folder in selection.folders {
            let tilde = folderPath(folder)
            let members = active.flatMap { file in
                catalog.links(of: file.id).filter { FolderRules.parent(of: locator.currentPath($0, name: file.name)) == tilde }
                    .map { (file, $0) }
            }
            if members.isEmpty && requireFolderFiles {
                throw ControlFailure(.notFound, "no protected file is directly in \(tilde)")
            }
            for (file, link) in members { take(file, link) }
        }
        return chosen
    }

    private func protect(path: String, groups: [String], content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let url = paths.expand(path)
        let tilde = paths.tildePath(url)
        if let link = volume.catalog.activeLink(path: tilde) {
            return try reimport(url, link: link, content: content, peer: peer)
        }
        if isRegularFile(url), let deleted = volume.catalog.deletedFile(linkPath: tilde),
           let link = volume.catalog.deletedLinks(path: tilde).first(where: { $0.fileID == deleted.id }) {
            return try revive(url, file: deleted, link: link, content: content, peer: peer)
        }
        let others = otherFiles(in: groups)
        try store.checkProtectable(url)
        try requireUnchanged(url, content: content)
        try requireApproval([], reason: .protectFile(path: tilde, groups: groups), seconds: 0, source: "protect", subject: tilde,
                            context: groups.isEmpty ? [:] : ["groups": .array(groups.map(JSONValue.string))], peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        if isRegularFile(url) { try requireUnchanged(url, content: content) }
        guard volume.catalog.activeLink(path: tilde) == nil else { throw ControlFailure(.exists, alreadyProtected(tilde)) }
        guard otherFiles(in: groups).isSubset(of: others) else { throw changedDuringPrompt(groups) }
        let entry = try store.protect(url, groups: groups)
        try refreshCatalog()
        audit.record(.protect, file: tilde, ["size": .number(Double(entry.file.size)), "id": .string(entry.file.id)])
        intakeState.withLock { $0.taken(tilde) }
        return .entry(entry)
    }

    private func reimport(_ url: URL, link: VaultLink, content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let tilde = paths.tildePath(url)
        guard isRegularFile(url) else { throw ControlFailure(.exists, alreadyProtected(tilde)) }
        try requireUnchanged(url, content: content)
        guard let file = volume.catalog.file(id: link.fileID) else { throw VaultDatabaseError.fileNotFound(link.fileID) }
        guard file.state == .active else { throw VaultStoreError.fileDeleted(file.id) }
        try requireApproval([target(file, link: link)], reason: .reimport(revived: []), seconds: 0, source: "reimport", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try requireUnchanged(url, content: content)
        guard volume.catalog.activeLink(path: tilde)?.id == link.id else { throw ControlFailure(.failure, "\(tilde) changed during the prompt") }
        let entry = try reimportReplaced(url, tilde: tilde, fields: [:])
        linkMemory.withLock { $0.forget([link.id]) }
        return .entry(entry)
    }

    private func revive(_ url: URL, file: VaultFile, link: VaultLink, content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let tilde = paths.tildePath(url)
        try requireUnchanged(url, content: content)
        try requireApproval([target(file, link: link)], reason: .reimport(revived: [file.id]), seconds: 0, source: "reimport", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try requireUnchanged(url, content: content)
        guard volume.catalog.activeLink(path: tilde) == nil, volume.catalog.deletedFile(linkPath: tilde)?.id == file.id else {
            throw ControlFailure(.failure, "\(tilde) changed during the prompt")
        }
        let entry = try reviveReplaced(url, tilde: tilde, fileID: file.id, fields: [:])
        linkMemory.withLock { $0.forget([link.id]) }
        return .entry(entry)
    }

    private func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    private func requireUnchanged(_ url: URL, content: Data) throws {
        let tilde = paths.tildePath(url)
        guard content.count <= VaultStore.maxFileSize else { throw VaultStoreError.tooLarge(tilde) }
        guard try FileIO.matches(url, content: content, limit: VaultStore.maxFileSize) else { throw ControlFailure(.failure, "\(tilde) changed after it was read") }
    }

    private func contentChanged(_ fileID: String) {
        grants.end(fileID, reason: .updated).forEach(recordEnd)
    }

    private func update(path: String, content: Data, peer: any ControlPeer) throws -> ControlResponse {
        let catalog = volume.catalog
        let tilde = paths.tildePath(paths.expand(path))
        guard let link = linkAt(path, in: catalog), let file = catalog.file(id: link.fileID) else {
            throw VaultStoreError.notProtected(tilde)
        }
        guard file.state == .active else { throw VaultStoreError.fileDeleted(file.id) }
        guard content.count <= VaultStore.maxFileSize else { throw VaultStoreError.tooLarge(tilde) }
        try requireApproval([target(file, link: link)], reason: .update, seconds: 0, source: "update", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        let entry = try store.update(fileID: file.id, content: content, committed: contentChanged)
        try refreshCatalog()
        audit.record(.update, file: tilde, ["size": .number(Double(entry.file.size)), "version": .string(lastVersionID(of: entry.file.id))])
        return .entry(entry)
    }

    private func protectFolder(path: String, groups: [String], peer: any ControlPeer) throws -> ControlResponse {
        let url = paths.expand(path)
        let tilde = try store.checkNewFolder(url)
        let shown = plainFiles(in: url)
        let approved = try approveWatching(tilde, groups: groups, plainPaths: shown.keys.sorted(), peer: peer)
        let report: FolderReport
        do {
            mutation.lock()
            defer { mutation.unlock() }
            guard Self.keys(joining(groups, filesIn: tilde)).isSubset(of: approved) else {
                throw ControlFailure(.failure, "the files in \(tilde) changed during the prompt; nothing was changed. Try again")
            }
            let now = Date()
            let folder = try store.protectFolder(url, groups: groups, now: now)
            try refreshCatalog()
            audit.record(.folderWatch, file: folder.path, folder.groups.isEmpty ? [:] : ["groups": .array(folder.groups.map(JSONValue.string))])
            try giveGroups(of: folder)
            let intake = takeIn(folder, now: now, approved: shown)
            report = FolderReport(folder: folder, protected: intake.protected, skipped: intake.skipped,
                                  subfolders: FolderRules.subfolders(in: paths.expand(folder.path)))
        }
        foldersChanged()
        return .folder(report)
    }

    /// Scans every watched folder once. Its settled new files wait in `FolderIntakeState.queue` for the prompt of
    /// `confirmIntake`. A plain file that replaced a link, or that took the path of a deleted file, is left to `settleLinks`,
    /// which asks for an approval first. The daemon's folder watcher calls this; it holds the same lock as every other
    /// change to the vault.
    package func scanWatchedFolders(now: Date = Date()) -> FolderIntake {
        mutation.lock()
        defer { mutation.unlock() }
        let folders = volume.catalog.folders
        intakeState.withLock { $0.retainFolders(Set(folders.map(\.path))) }
        var total = FolderIntake()
        for folder in folders { total.append(takeIn(folder, now: now)) }
        total.nextAsk = nextIntakeAsk()
        return total
    }

    private func plainFiles(in directory: URL) -> [String: FileStamp] {
        var files: [String: FileStamp] = [:]
        for candidate in (try? FolderRules.candidates(in: directory)) ?? [] {
            let url = directory.appending(path: candidate.name)
            let tilde = paths.tildePath(url)
            guard volume.catalog.activeLink(path: tilde) == nil,
                  !volume.catalog.deletedLinks(path: tilde).contains(where: isRevivable),
                  (try? checkIntake(url, candidate.stamp, tilde: tilde)) != nil else { continue }
            files[tilde] = candidate.stamp
        }
        return files
    }

    func checkIntake(_ url: URL, _ stamp: FileStamp, tilde: String) throws {
        guard stamp.size <= VaultStore.maxFileSize else { throw VaultStoreError.tooLarge(tilde) }
        guard stamp.linkCount <= 1 else { throw VaultStoreError.hardLinked(tilde) }
        guard access(url.path(percentEncoded: false), R_OK) == 0 else {
            throw FileIOError.posix(operation: "open", path: url.path(percentEncoded: false), errno: errno)
        }
    }

    /// Looks at the new files of `folder`. A file in `approved` with the same stamp was in the folder when the person
    /// approved the watch, and is protected now. Every other settled new file waits for the prompt of `confirmIntake`.
    private func takeIn(_ folder: VaultFolder, now: Date, approved: [String: FileStamp] = [:]) -> FolderIntake {
        var intake = FolderIntake()
        let directory = paths.expand(folder.path)
        guard let candidates = try? FolderRules.candidates(in: directory) else {
            intakeState.withLock { $0.retain([], in: folder.path) }
            return intake
        }
        var seen = Set<String>()
        for candidate in candidates {
            let url = directory.appending(path: candidate.name)
            let tilde = paths.tildePath(url)
            seen.insert(tilde)
            guard volume.catalog.activeLink(path: tilde) == nil else { continue }
            if let deleted = volume.catalog.deletedLinks(path: tilde).first(where: isRevivable) {
                intake.revivals.append(deleted.id)
                continue
            }
            let preapproved = approved[tilde] == candidate.stamp
            guard preapproved || intakeState.withLock({ $0.isSettled(tilde, candidate.stamp, now: now) }) else {
                intake.waiting.append(tilde)
                continue
            }
            if intakeState.withLock({ $0.hasFailed(tilde, candidate.stamp) }) { continue }
            do {
                try checkIntake(url, candidate.stamp, tilde: tilde)
                if preapproved {
                    intake.protected.append(try protect(url, tilde: tilde, folder: folder, expected: candidate.stamp))
                    intakeState.withLock { $0.taken(tilde) }
                } else {
                    let file = IntakeFile(path: tilde, folder: folder.path, stamp: candidate.stamp)
                    intakeState.withLock { state in
                        state.clearSkip(tilde)
                        state.queue.offer(file, now: now)
                    }
                }
            } catch {
                let skip = recordIntakeSkip(error, file: IntakeFile(path: tilde, folder: folder.path, stamp: candidate.stamp))
                intake.skipped.append(skip.value)
                if skip.isNew { intake.newSkips.append(skip.value) }
            }
        }
        intakeState.withLock { $0.retain(seen, in: folder.path) }
        return intake
    }

    func protect(_ url: URL, tilde: String, folder: VaultFolder, expected: FileStamp) throws -> FileEntry {
        let entry = try store.protect(url, groups: folder.groups, expected: expected)
        try refreshCatalog()
        audit.record(.protect, file: tilde, ["size": .number(Double(entry.file.size)), "id": .string(entry.file.id),
                                         "folder": .string(folder.path)])
        return entry
    }

    func reimportReplaced(_ url: URL, tilde: String, fields: [String: JSONValue]) throws -> FileEntry {
        let entry = try store.reimport(url, committed: contentChanged)
        try refreshCatalog()
        recordReimport(entry, tilde: tilde, fields: fields)
        return entry
    }

    func reviveReplaced(_ url: URL, tilde: String, fileID: String, fields: [String: JSONValue]) throws -> FileEntry {
        let entry = try store.revive(fileID: fileID, from: url)
        try refreshCatalog()
        audit.record(.undelete, file: tilde, fields.merging(["id": .string(fileID), "replaced": .bool(true)]) { $1 })
        recordReimport(entry, tilde: tilde, fields: fields)
        return entry
    }

    private func recordReimport(_ entry: FileEntry, tilde: String, fields: [String: JSONValue]) {
        audit.record(.update, file: tilde, fields.merging(["reimport": .bool(true), "size": .number(Double(entry.file.size)),
                                                           "version": .string(lastVersionID(of: entry.file.id))]) { $1 })
        intakeState.withLock { $0.taken(tilde) }
    }

    private func lastVersionID(of fileID: String) -> String {
        volume.catalog.versions(of: fileID).max { $0.replaced < $1.replaced }?.id ?? ""
    }

    func recordIntakeSkip(_ error: any Error, file: IntakeFile, reason: FolderSkip.Reason? = nil) -> (value: FolderSkip, isNew: Bool) {
        let skip = FolderSkip(path: file.path, reason: reason ?? Self.skipReason(error), detail: describeVaultError(error))
        let isNew = intakeState.withLock { $0.recordSkip(skip, file.stamp) }
        if isNew {
            audit.record(.folderSkip, file: file.path, ["folder": .string(file.folder), "reason": .string(skip.reason.rawValue)])
        }
        return (skip, isNew)
    }

    private static func skipReason(_ error: any Error) -> FolderSkip.Reason {
        switch error {
        case VaultStoreError.tooLarge: .tooLarge
        case VaultStoreError.hardLinked: .hardLinked
        case FileIOError.posix(_, _, let code) where code == EACCES || code == EPERM: .unreadable
        default: .failed
        }
    }

    private func delete(_ item: ItemRef, peer: any ControlPeer) throws -> ControlResponse {
        let catalog = volume.catalog
        let file: VaultFile
        let link: VaultLink?
        switch item {
        case .id(let id):
            if let found = catalog.file(id: id) {
                file = found
                link = catalog.links(of: id).first
            } else if let found = catalog.link(id: id), let owner = catalog.file(id: found.fileID) {
                file = owner
                link = found
            } else {
                throw VaultDatabaseError.fileNotFound(id)
            }
        case .path(let path):
            guard let found = linkAt(path, in: catalog), let owner = catalog.file(id: found.fileID), owner.state == .active else {
                throw VaultStoreError.notProtected(paths.tildePath(paths.expand(path)))
            }
            file = owner
            link = found
        }
        guard file.state == .active else { throw ControlFailure(.notFound, "file \(file.id) is already deleted") }
        try requireApproval([target(file, link: link)], reason: .delete, seconds: 0, source: "delete", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        let entry = try store.delete(fileID: file.id)
        try refreshCatalog()
        grants.end(file.id, reason: .deleted).forEach(recordEnd)
        audit.record(.delete, file: entry.displayPath, ["id": .string(file.id)])
        return .entry(entry)
    }

    private func undelete(_ item: ItemRef, peer: any ControlPeer) throws -> ControlResponse {
        let fileID = try undeleteID(item)
        let asked = deletedGroups(of: fileID)
        if let file = volume.catalog.file(id: fileID) {
            try requireApproval([target(file, link: volume.catalog.links(of: fileID).first)], reason: .undelete(groups: asked), seconds: 0,
                                source: "undelete", context: asked.isEmpty ? [:] : ["groups": .array(asked.map(JSONValue.string))], peer: peer)
        }
        mutation.lock()
        defer { mutation.unlock() }
        guard try undeleteID(item) == fileID, Set(deletedGroups(of: fileID)).isSubset(of: asked) else {
            throw ControlFailure(.failure, "the file changed during the prompt; nothing was changed. Try again")
        }
        let before = try store.entry(fileID: fileID)
        let wasInPlace = before.links.first.map { link in
            if case .inPlace = LinkLocator(paths: paths).locate(link, name: before.file.name) { true } else { false }
        } ?? false
        let entry = try store.undelete(fileID: fileID)
        try refreshCatalog()
        var fields: [String: JSONValue] = ["id": .string(fileID)]
        if before.file.state == .deleted && !wasInPlace { fields["relinked"] = .bool(true) }
        audit.record(.undelete, file: entry.displayPath, fields)
        linkMemory.withLock { $0.forget(entry.links.map(\.id)) }
        return .entry(entry)
    }

    private func undeleteID(_ item: ItemRef) throws -> String {
        switch item {
        case .id(let id):
            return id
        case .path(let path):
            let tilde = paths.tildePath(paths.expand(path))
            guard let file = volume.catalog.deletedFile(linkPath: tilde) else {
                throw ControlFailure(.notFound, "no deleted file has the path \(tilde)")
            }
            return file.id
        }
    }

    /// The groups that undeleting `fileID` brings it back into: its groups when it is deleted, none otherwise.
    private func deletedGroups(of fileID: String) -> [String] {
        guard let file = volume.catalog.file(id: fileID), file.state == .deleted else { return [] }
        return file.groups
    }

    private func purgeVersions(fileIDs: [String], peer: any ControlPeer) throws -> ControlResponse {
        let targets = try versionTargets(fileIDs, in: volume.catalog)
        let chosen = targets.map(\.file.id)
        let approved = keptVersionIDs(of: chosen)
        try requireApproval(targets, reason: .purgeVersions, seconds: 0, source: "purge", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        guard keptVersionIDs(of: chosen) == approved else {
            throw ControlFailure(.failure, "the old versions changed during the prompt; nothing was removed. Try again")
        }
        let removed = try store.database.purgeVersions(fileIDs: chosen)
        try refreshCatalog()
        for fileID in Set(removed.map(\.fileID)).sorted() {
            audit.record(.purge, file: volume.catalog.displayPath(fileID: fileID) ?? fileID,
                         ["id": .string(fileID), "versions": .number(Double(removed.count { $0.fileID == fileID }))])
        }
        return .purgedVersions(removed)
    }

    private func keptVersionIDs(of fileIDs: [String]) -> Set<String> {
        Set(fileIDs.flatMap { volume.catalog.versions(of: $0).map(\.id) })
    }

    private func versionTargets(_ fileIDs: [String], in catalog: VaultCatalog) throws -> [Target] {
        for id in fileIDs where catalog.file(id: id) == nil { throw VaultDatabaseError.fileNotFound(id) }
        let chosen = fileIDs.isEmpty ? Array(Set(catalog.versions.map(\.fileID))).sorted() : fileIDs.filter { !catalog.versions(of: $0).isEmpty }
        guard !chosen.isEmpty else { throw ControlFailure(.notFound, "no old versions to purge") }
        return chosen.compactMap { id in
            catalog.file(id: id).map { Target(file: $0, link: nil, path: catalog.displayPath(fileID: id) ?? $0.name) }
        }
    }

    private func purge(fileIDs: [String], allDeleted: Bool, peer: any ControlPeer) throws -> ControlResponse {
        var chosen = fileIDs
        if allDeleted {
            chosen += volume.catalog.files.filter { $0.state == .deleted }.map(\.id).filter { !chosen.contains($0) }
        }
        guard !chosen.isEmpty else { throw ControlFailure(.notFound, "no deleted files to purge") }
        let targets = try deletedTargets(chosen, in: volume.catalog)
        try requireApproval(targets, reason: .purge, seconds: 0, source: "purge", peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        _ = try deletedTargets(chosen, in: volume.catalog)
        var purged: [FileEntry] = []
        for id in chosen {
            let entry = try store.purge(fileID: id)
            audit.record(.purge, file: entry.displayPath, ["id": .string(id)])
            purged.append(entry)
        }
        try refreshCatalog()
        return .purged(purged)
    }

    private func deletedTargets(_ fileIDs: [String], in catalog: VaultCatalog) throws -> [Target] {
        try fileIDs.map { id in
            guard let file = catalog.file(id: id) else { throw VaultDatabaseError.fileNotFound(id) }
            guard file.state == .deleted else { throw VaultStoreError.fileActive(id) }
            return Target(file: file, link: nil, path: catalog.displayPath(fileID: id) ?? file.name)
        }
    }

    private func unprotect(_ selection: FileSelection, peer: any ControlPeer) throws -> ControlResponse {
        let epoch = grants.approvalEpoch
        let catalog = volume.catalog
        var selection = selection
        let namedFolders = selection.paths.filter { catalog.folder(path: folderPath($0)) != nil }
        selection.paths.removeAll { namedFolders.contains($0) }
        selection.folders += namedFolders
        let stopping = selection.all ? catalog.folders : selection.folders.compactMap { catalog.folder(path: folderPath($0)) }
        let missing = Set(stopping.filter { !FolderRules.isFolder(paths.expand($0.path)) }.map(\.path))
        selection.folders.removeAll { missing.contains(folderPath($0)) }
        let targets = try select(selection, requireFolderFiles: false)
        guard !targets.isEmpty else {
            guard !stopping.isEmpty else { throw ControlFailure(.notFound, "no protected files match") }
            mutation.lock()
            defer { mutation.unlock() }
            try unwatch(stopping)
            return .unprotected([])
        }
        let stoppingPaths = Set(stopping.map(\.path))
        for target in targets {
            try checkUnprotectable(target)
            if let folder = catalog.watchedFolder(holding: target.path), !stoppingPaths.contains(folder.path) {
                throw ControlFailure(.usage, "\(target.path) is in the watched folder \(folder.path); run "
                    + (ShellText.pathWord(folder.path).map { "`shisa unprotect --dir \($0)`" } ?? "`shisa unprotect` with the folder path") + " "
                    + "to stop watching and unprotect all its files, or move the file out of the folder first")
            }
        }
        let session = try requireApproval(targets, reason: .unprotect, seconds: 1, source: "unprotect",
                                          foldersToUnwatch: stopping.isEmpty ? nil : stopping.map(\.path), peer: peer)
        mutation.lock()
        defer { mutation.unlock() }
        try checkAccess(epoch, fileIDs: targets.map(\.file.id), endOnLock: true, peer: peer)
        try unwatch(stopping)
        var unprotected: [FileEntry] = []
        do {
            for target in targets {
                guard let link = target.link else { continue }
                unprotected.append(try unprotect(target, link: link, session: session) {
                    try self.checkAccess(epoch, fileIDs: [], endOnLock: true, peer: peer)
                })
            }
        } catch {
            throw stillProtected(after: error, in: stopping)
        }
        return .unprotected(unprotected)
    }

    private func unprotect(_ target: Target, link: VaultLink, session: any UnlockSession, checkAccess: () throws -> Void) throws -> FileEntry {
        try checkAccess()
        let plaintext = try session.decrypt(loadDocument(target.file.id), expectedID: target.file.id, checkAccess: checkAccess)
        try grants.withPlaintextExport {
            try writePlainFile(plaintext, at: paths.expand(target.path), checkAccess: checkAccess)
        }
        grants.end(target.file.id, reason: .unprotected).forEach(recordEnd)
        let file = try store.database.markDeleted(fileID: target.file.id, removingLink: link.id)
        try refreshCatalog()
        audit.record(.unprotect, file: target.path, ["id": .string(target.file.id)])
        var plainLink = link
        plainLink.path = target.path
        return FileEntry(file: file, links: [plainLink])
    }

    private func stillProtected(after error: any Error, in stopped: [VaultFolder]) -> ControlFailure {
        let failure = controlFailure(error)
        guard !stopped.isEmpty, let remaining = try? select(FileSelection(folders: stopped.map(\.path)), requireFolderFiles: false),
              !remaining.isEmpty
        else { return failure }
        let folders = stopped.map(\.path).joined(separator: ", ")
        let finish = stopped.map { ShellText.pathWord($0.path).map { "`shisa unprotect -d \($0)`" } ?? "`shisa unprotect -d` with \($0.path)" }
            .joined(separator: " and ")
        return ControlFailure(failure.code, "\(failure.message). Shisa stopped watching \(folders), but these files are still protected: "
            + remaining.map(\.path).joined(separator: ", ") + ". Fix the cause, then run \(finish) to unprotect them", check: failure.check)
    }

    private func unwatch(_ folders: [VaultFolder]) throws {
        guard !folders.isEmpty else { return }
        defer { foldersChanged() }
        for folder in folders {
            try store.removeFolder(path: folder.path)
            try refreshCatalog()
            audit.record(.folderUnwatch, file: folder.path)
        }
        let watched = Set(volume.catalog.folders.map(\.path))
        intakeState.withLock { $0.retainFolders(watched) }
    }

    private func checkUnprotectable(_ target: Target) throws {
        guard let link = target.link else {
            throw VaultStoreError.noLink(target.file.id)
        }
        switch LinkLocator(paths: paths).locate(link, name: target.file.name) {
        case .folderMissing, .volumeMissing:
            throw VaultStoreError.folderMissing(target.path)
        case .replaced:
            let protect = ShellText.pathWord(target.path).map { "run `shisa protect \($0)` to re-import it, or " } ?? ""
            throw ControlFailure(.failure, "\(target.path) holds a plain file; \(protect)move it away")
        case .wrongTarget:
            throw ControlFailure(.failure, "\(target.path) is a link that does not point into the vault; move it away first")
        case .removed, .trashed, .inPlace, .moved:
            break
        }
    }

    private func writePlainFile(_ plaintext: SecureBytes, at target: URL, checkAccess: () throws -> Void) throws {
        let directory = target.deletingLastPathComponent()
        let temp = directory.appending(path: ".\(target.lastPathComponent).shisa-unprotect-\(UUID().uuidString.prefix(8))")
        do {
            do {
                defer { plaintext.wipe() }
                try checkAccess()
                try plaintext.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: temp) }
            }
            try checkAccess()
            try FileIO.rename(from: temp, to: target)
        } catch {
            Darwin.unlink(temp.path(percentEncoded: false))
            throw error
        }
        try FileIO.fsyncDirectory(directory)
    }

    private func checkAccess(_ epoch: GrantTable.ApprovalEpoch, fileIDs: [String], endOnLock: Bool, peer: any ControlPeer) throws {
        guard !Task.isCancelled, !peer.waitForClosure(timeout: 0), !endOnLock || !unlocker.screenLocked,
              grants.isCurrent(epoch, fileIDs: fileIDs, endOnLock: endOnLock) else {
            throw ControlFailure(.denied, "approval cancelled")
        }
    }

    private func publish(_ new: [NewGrant], epoch: GrantTable.ApprovalEpoch, peer: any ControlPeer) throws {
        let locked = new.contains(where: { $0.endOnLock }) && unlocker.screenLocked
        guard let ended = grants.install(new, epoch: epoch, cancelled: { locked || peer.waitForClosure(timeout: 0) }) else {
            throw ControlFailure(.denied, "approval cancelled")
        }
        ended.forEach(recordEnd)
    }

    private func approve(_ selection: FileSelection, seconds: Int?, endOnLock: Bool, peer: any ControlPeer) throws -> ControlResponse {
        let epoch = grants.approvalEpoch
        let targets = try resolve(selection)
        let settings = config.withLock { $0 }
        let requested = seconds ?? settings.windowSeconds
        guard requested > 0 else { throw ControlFailure(.usage, "the duration must be positive") }
        let initial = min(requested, settings.maxApproveSeconds)
        let expansion = expand(targets)
        let session = try requireApproval(targets, companions: expansion, reason: .approve(endOnLock: endOnLock),
                                          seconds: initial, source: "approve", maximumSeconds: settings.maxApproveSeconds, peer: peer)
        let lifetime = session.accessSeconds.map { min(settings.maxApproveSeconds, Config.maxWindowSeconds, max(1, $0)) } ?? initial
        let decrypted = try decryptAll(session, Unlocking.all(targets, expansion), source: "approve",
                                       epoch: epoch, endOnLock: endOnLock, peer: peer)
        let until = Date().addingTimeInterval(TimeInterval(lifetime))
        try publish(decrypted.map { unlocking, plaintext in
            NewGrant(fileID: unlocking.target.file.id, plaintext: plaintext, source: .approve, expiry: .at(until), endOnLock: endOnLock)
        }, epoch: epoch, peer: peer)
        for (unlocking, _) in decrypted {
            audit.record(.approved, file: unlocking.target.path,
                         unlocking.fields(["source": .string("approve"), "seconds": .number(Double(lifetime))]))
        }
        return .granted(decrypted.compactMap { grants.info($0.0.target.file.id) })
    }

    private func lease(_ selection: FileSelection, seconds: Int?, endOnLock: Bool, command: [String], peer: any ControlPeer) {
        let leaseID = UUID()
        let granted: [GrantInfo]
        do {
            guard !command.isEmpty else { throw ControlFailure(.usage, "a lease needs a command") }
            let epoch = grants.approvalEpoch
            let targets = try resolve(selection)
            let settings = config.withLock { $0 }
            let requested = seconds ?? settings.maxLeaseSeconds
            guard requested > 0 else { throw ControlFailure(.usage, "the duration must be positive") }
            let lifetime = min(requested, settings.maxLeaseSeconds)
            let expansion = expand(targets)
            let session = try requireApproval(targets, companions: expansion, reason: .run(commandLine: command, endOnLock: endOnLock),
                                              seconds: lifetime,
                                              source: "run", peer: peer)
            let decrypted = try decryptAll(session, Unlocking.all(targets, expansion), source: "run",
                                           epoch: epoch, endOnLock: endOnLock, peer: peer)
            let cap = Date().addingTimeInterval(TimeInterval(lifetime))
            try publish(decrypted.map { unlocking, plaintext in
                NewGrant(fileID: unlocking.target.file.id, plaintext: plaintext, source: .run, expiry: .lease(id: leaseID, cap: cap), endOnLock: endOnLock)
            }, epoch: epoch, peer: peer)
            for (unlocking, _) in decrypted {
                audit.record(.approved, file: unlocking.target.path,
                             unlocking.fields(["source": .string("run"), "seconds": .number(Double(lifetime))]))
            }
            granted = decrypted.compactMap { grants.info($0.0.target.file.id) }
            audit.record(.leaseStart, ["command": .array(command.map(JSONValue.string)), "files": .number(Double(decrypted.count))])
        } catch {
            peer.send(errorResponse(error))
            return
        }
        guard peer.send(.granted(granted)) else {
            endLease(leaseID, reason: "closed")
            return
        }
        while true {
            if peer.waitForClosure(timeout: Self.leasePollInterval) {
                endLease(leaseID, reason: "closed")
                return
            }
            if let reason = grants.takeLeaseEnd(leaseID) {
                peer.send(.leaseEnded(reason: reason))
                audit.record(.leaseEnd, ["reason": .string(reason.rawValue)])
                return
            }
        }
    }

    private func endLease(_ leaseID: UUID, reason: String) {
        grants.endLease(leaseID).forEach(recordEnd)
        audit.record(.leaseEnd, ["reason": .string(reason)])
    }

    /// Asks for an approval of `reason` for `targets` and their companions. A request may name no file (a group change
    /// that no file has yet); its audit entries then carry `subject` as the file, if any. `context` goes in every audit entry.
    @discardableResult
    func requireApproval(
        _ targets: [Target], companions expansion: Expansion = .none, reason: Reason, seconds: Int, source: String,
        maximumSeconds: Int? = nil, subject: String? = nil, context: [String: JSONValue] = [:], foldersToUnwatch: [String]? = nil, peer: (any ControlPeer)?
    ) throws -> any UnlockSession {
        let audited = Unlocking.all(targets, expansion)
        @Sendable func record(_ event: AuditEvent, _ fields: [String: JSONValue]) {
            let fields = fields.merging(context) { $1 }
            guard !audited.isEmpty else {
                audit.record(event, file: subject, fields)
                return
            }
            for unlocking in audited { audit.record(event, file: unlocking.target.path, unlocking.fields(fields)) }
        }
        let request = ApprovalRequest(files: targets.map(\.reference), companions: expansion.companions, reason: reason,
                                      requestedSeconds: seconds, created: Date(), maximumSeconds: maximumSeconds, foldersToUnwatch: foldersToUnwatch)
        let outcome: UnlockOutcome = unlocker.screenLocked ? .refused(.screenLocked) : awaitUnlock(request, peer: peer) {
            record(.prompt, ["source": .string(source)])
        }
        switch outcome {
        case .refused(.screenLocked):
            record(.denied, ["source": .string(source), "result": .string("screen_lock")])
            throw ScreenLocked()
        case .approved(let session):
            return session
        case .refused(.timedOut):
            record(.timeout, ["source": .string(source)])
            throw ControlFailure(.denied, "the approval prompt timed out")
        case .refused(.failed(let message)):
            record(.denied, ["source": .string(source), "result": .string("failed")])
            throw ControlFailure(.failure, "approval failed: \(message)")
        case .refused(let result):
            let text = result == .cancelled ? "cancelled" : "denied"
            record(.denied, ["source": .string(source), "result": .string(text)])
            throw ControlFailure(.denied, "approval \(text)")
        }
    }

    private func decryptAll(_ session: any UnlockSession, _ all: [Unlocking], source: String,
                            epoch: GrantTable.ApprovalEpoch, endOnLock: Bool, peer: any ControlPeer) throws -> [(Unlocking, SecureBytes)] {
        let fileIDs = all.map(\.target.file.id)
        func check() throws {
            try checkAccess(epoch, fileIDs: fileIDs, endOnLock: endOnLock, peer: peer)
        }
        var done: [(Unlocking, SecureBytes)] = []
        do {
            for unlocking in all {
                let id = unlocking.target.file.id
                try check()
                done.append((unlocking, try session.decrypt(loadDocument(id), expectedID: id, checkAccess: check)))
            }
        } catch {
            done.forEach { $0.1.wipe() }
            let failure = controlFailure(error)
            let cancelled = failure.code == .denied || error is CancellationError
            for unlocking in all {
                audit.record(.denied, file: unlocking.target.path,
                             unlocking.fields(["source": .string(source), "result": .string(cancelled ? "cancelled" : "failed")]))
            }
            if cancelled { throw ControlFailure(.denied, "approval cancelled") }
            throw ControlFailure(.failure, "could not decrypt: \(failure.message)", check: failure.check)
        }
        return done
    }

    private func awaitUnlock(_ request: ApprovalRequest, peer: (any ControlPeer)?, onStart: @escaping @Sendable () -> Void) -> UnlockOutcome {
        let box = UnlockBox()
        let unlocker = unlocker
        let task = Task.detached {
            let outcome = await TimedUnlock.run(unlocker, request, timeout: Self.promptTimeout, onStart: onStart)
            box.outcome.withLock { $0 = outcome }
            box.done.signal()
        }
        var peerGone = false
        while box.done.wait(timeout: .now()) == .timedOut {
            guard let peer else {
                box.done.wait()
                break
            }
            if peer.waitForClosure(timeout: 0.2) {
                peerGone = true
                task.cancel()
                box.done.wait()
                break
            }
        }
        let outcome = box.outcome.withLock { $0 } ?? .refused(.failed(message: "no result"))
        return peerGone ? .refused(.cancelled) : outcome
    }

}
