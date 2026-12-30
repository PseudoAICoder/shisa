import CryptoKit
import Darwin
import Foundation
import ShisaCore
import ShisaXPC
import Synchronization
@testable import ShisaControl

final class FakeUnlocker: QueuingUnlocker, UnlockSession {
    enum Behaviour: Sendable {
        case approve
        case approveFor(Int)
        case refuse(ApprovalResult)
        case waitForCancel
        case approveAfter(@Sendable () -> Void)
    }

    let deviceKey: SoftwareDeviceKey
    let locked = Mutex(false)
    var screenLocked: Bool { locked.withLock { $0 } }
    let behaviour = Mutex<Behaviour>(.approve)
    let calls = Mutex<[ApprovalRequest]>([])
    let cancelled = Mutex(false)
    let unwrappedIDs = Mutex<[String]>([])
    let afterUnwrap = Mutex<(@Sendable (SecureBytes) -> Void)?>(nil)

    func unwrapFileKey(_ document: StoreDocument, expectedID: String) throws -> SecureBytes {
        unwrappedIDs.withLock { $0.append(expectedID) }
        let key = try SoftwareKeySession(key: deviceKey).unwrapFileKey(document, expectedID: expectedID)
        afterUnwrap.withLock { $0 }?(key)
        return key
    }

    init(deviceKey: SoftwareDeviceKey) {
        self.deviceKey = deviceKey
    }

    var callCount: Int { calls.withLock { $0.count } }

    func set(_ behaviour: Behaviour) {
        self.behaviour.withLock { $0 = behaviour }
    }

    func unlock(_ request: ApprovalRequest) async -> UnlockOutcome {
        await unlock(request) {}
    }

    func unlock(_ request: ApprovalRequest, onStart: @Sendable () -> Void) async -> UnlockOutcome {
        if case .refuse(.screenLocked) = behaviour.withLock({ $0 }) { return .refused(.screenLocked) }
        onStart()
        calls.withLock { $0.append(request) }
        switch behaviour.withLock({ $0 }) {
        case .approve:
            return .approved(self)
        case .approveFor(let seconds):
            return .approved(SoftwareKeySession(key: deviceKey, accessSeconds: seconds))
        case .refuse(let result):
            return .refused(result)
        case .approveAfter(let action):
            action()
            return .approved(self)
        case .waitForCancel:
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            cancelled.withLock { $0 = true }
            return .refused(.cancelled)
        }
    }
}

/// Asks `front` for the status at the moment that it gets each reply, as a fast client does.
final class NextRequestPeer: ControlPeer {
    let role = CallerRole.cli
    private let front: DaemonHandler
    private let replies = FakePeer()
    private let states = Mutex<[VaultStatus.State]>([])

    init(_ front: DaemonHandler) {
        self.front = front
    }

    var sent: [ControlResponse] { replies.sent }
    var nextStates: [VaultStatus.State] { states.withLock { $0 } }

    func send(_ response: ControlResponse) -> Bool {
        let next = FakePeer()
        front.handle(.status, peer: next)
        if case .status(let report)? = next.sent.last { states.withLock { $0.append(report.vault.state) } }
        return replies.send(response)
    }

    func openStream(_ response: ControlResponse, receive: @escaping @Sendable (ControlRequest) -> ControlResponse) -> Bool { false }
    func closeStream() { replies.close() }
    func waitForClosure(timeout: TimeInterval) -> Bool { replies.waitForClosure(timeout: timeout) }
}

final class FakePeer: ControlPeer {
    let role: CallerRole
    let responses = Mutex<[ControlResponse]>([])
    let closed = Mutex(false)

    private let disconnected: @Sendable () -> Bool

    init(role: CallerRole = .cli, disconnected: @escaping @Sendable () -> Bool = { false }) {
        self.role = role
        self.disconnected = disconnected
    }

    func openStream(_ response: ControlResponse, receive: @escaping @Sendable (ControlRequest) -> ControlResponse) -> Bool {
        send(response)
    }

    @discardableResult
    func send(_ response: ControlResponse) -> Bool {
        responses.withLock { $0.append(response) }
        return !closed.withLock { $0 }
    }

    func waitForClosure(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if closed.withLock({ $0 }) { return true }
            usleep(5_000)
        }
        return closed.withLock { $0 } || disconnected()
    }

    func closeStream() { close() }

    func close() {
        closed.withLock { $0 = true }
    }

    var sent: [ControlResponse] { responses.withLock { $0 } }

    func waitForResponses(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while sent.count < count {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

final class MountedFlag: Sendable {
    private let state = Mutex(true)

    var value: Bool { state.withLock { $0 } }

    func set(_ newValue: Bool) {
        state.withLock { $0 = newValue }
    }
}

final class ControlRig: Sendable {
    let root: URL
    let paths: VaultPaths
    let device: SoftwareDeviceKey
    let recovery: RecoveryKey
    let unlocker: FakeUnlocker
    let grants = GrantTable(coolOffSeconds: 30)
    let gate: Gate
    let volume: VaultVolume
    let store: VaultStore
    let handler: ControlHandler
    let audit: AuditLog
    let mounted = MountedFlag()

    init(config: Config = Config()) throws {
        let created = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "shisad-ctl-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
        root = created
        paths = VaultPaths(home: root)
        device = try SoftwareDeviceKey()
        recovery = try RecoveryKey.generate()
        unlocker = FakeUnlocker(deviceKey: device)
        audit = AuditLog(url: paths.auditLog)
        let recipients = RecipientPublicKeys(device: device.publicKeys, recovery: recovery.publicKeys)
        let database = try VaultDatabase.create(at: paths.databaseFile, integrityKey: SymmetricKey(size: .bits256),
                                                recipients: recipients, epoch: 1)
        store = VaultStore(paths: paths, database: database)
        gate = Gate(grants: grants, unlocker: unlocker, audit: audit, ownerUID: getuid(), settings: GateSettings(config: config)) { id in
            try database.document(fileID: id)
        }
        volume = VaultVolume(paths: paths, catalog: VaultCatalog(), grants: grants, gate: gate)
        let flag = mounted
        handler = ControlHandler(
            paths: paths, store: store, volume: volume, grants: grants, gate: gate, unlocker: unlocker,
            audit: audit, config: config, mounted: { flag.value },
            trash: TrashLocator(roots: [root.appending(path: ".Trash").path(percentEncoded: false)])
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func plainFile(_ name: String, _ content: Data, directory: String = ".creds") throws -> URL {
        let url = root.appending(path: "\(directory)/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url)
        chmod(url.path(percentEncoded: false), 0o600)
        return url
    }

    func call(_ request: ControlRequest) async -> ControlResponse {
        let handler = handler
        return await withCheckedContinuation { continuation in
            Thread {
                let peer = FakePeer()
                handler.handle(request, peer: peer)
                continuation.resume(returning: peer.sent.last ?? .error(code: .failure, message: "no response"))
            }.start()
        }
    }

    @discardableResult
    func setUpProtected(_ name: String, _ content: Data, groups: [String] = []) async throws -> RigEntry {
        let url = try plainFile(name, content)
        guard case .entry(let entry) = await call(.protect(path: url.path(percentEncoded: false), groups: groups, content: content)),
              let rigEntry = RigEntry(entry)
        else {
            throw RigError.addFailed
        }
        unlocker.calls.withLock { calls in
            if case .protectFile? = calls.last?.reason { calls.removeLast() }
        }
        return rigEntry
    }

    var entries: [RigEntry] {
        let catalog = volume.catalog
        return catalog.files.filter { $0.state == .active }.compactMap { RigEntry(FileEntry(file: $0, links: catalog.links(of: $0.id))) }
    }

    func linkPath(_ entry: RigEntry) -> URL {
        paths.expand(entry.path)
    }

    func liveContent(_ entry: RigEntry) -> Data? {
        grants.liveGrant(entry.id).flatMap { try? $0.withUnsafeBytes { Data($0) } }
    }

    func storedFile(_ entry: RigEntry) -> VaultFile? {
        try? store.database.file(id: entry.id)
    }

    func document(_ entry: RigEntry) throws -> StoreDocument {
        try store.database.document(fileID: entry.id)
    }
}

struct RigEntry: Equatable {
    let id: String
    let linkID: String
    let path: String
    let groups: [String]
    let size: Int

    init?(_ entry: FileEntry) {
        guard let link = entry.links.first else { return nil }
        id = entry.file.id
        linkID = link.id
        path = link.path
        groups = entry.file.groups
        size = entry.file.size
    }
}

enum RigError: Error {
    case addFailed
}

func sampleContent(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    arc4random_buf(&bytes, count)
    return Data(bytes)
}

func isErrorCode(_ response: ControlResponse, _ expected: ControlErrorCode) -> Bool {
    if case .error(let code, _, _) = response { return code == expected }
    return false
}

func entryOf(_ response: ControlResponse) -> FileEntry? {
    if case .entry(let entry) = response { return entry }
    return nil
}
