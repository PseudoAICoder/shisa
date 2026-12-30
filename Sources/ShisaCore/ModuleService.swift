import Darwin
import Foundation
import ShisaFSProtocol
import Synchronization
import System

/// The items that one module connection has open, by path. `open` and `upgrade` that pass the gate add the path;
/// `close` removes it. A read needs an open item and a live grant.
public final class ModuleSession: Sendable {
    private struct State {
        var ended = false
        var handles: [String: UInt64] = [:]
        var pending: [String: Set<UUID>] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    func beginOpen(_ path: String) -> UUID? {
        state.withLock { state in
            guard !state.ended else { return nil }
            let ticket = UUID()
            state.pending[path, default: []].insert(ticket)
            return ticket
        }
    }

    func finishOpen(_ path: String, ticket: UUID, handle: UInt64?) -> Result<UInt64?, Errno> {
        state.withLock { state in
            guard state.pending[path]?.remove(ticket) != nil else { return .failure(Errno(rawValue: ECANCELED)) }
            if state.pending[path]?.isEmpty == true { state.pending[path] = nil }
            guard let handle else { return .success(nil) }
            return .success(state.handles.updateValue(handle, forKey: path))
        }
    }

    func handle(for path: String) -> UInt64? {
        state.withLock { $0.handles[path] }
    }

    func take(_ path: String) -> UInt64? {
        state.withLock {
            $0.pending[path] = nil
            return $0.handles.removeValue(forKey: path)
        }
    }

    func takeAll() -> [UInt64] {
        state.withLock { state in
            defer { state = State(ended: true) }
            return Array(state.handles.values)
        }
    }

    public var openPaths: [String] {
        state.withLock { $0.handles.keys.sorted() }
    }
}

/// The daemon's side of the module protocol (install spec 6.3): index data for `lookup`, `getattr` and
/// `enumerate` without a prompt, the gate for `open` and `upgrade`, bytes for `read` only while a grant is live, and an
/// audit line for `close`.
public final class ModuleService: Sendable {
    public static let protocolVersion = ModuleWire.version

    private let volume: VaultVolume
    private let audit: AuditLog?
    private let ownerUID: uid_t

    public init(volume: VaultVolume, audit: AuditLog?, ownerUID: uid_t) {
        self.volume = volume
        self.audit = audit
        self.ownerUID = ownerUID
    }

    /// Answers one request. For a read, `deliver` gets the bytes before this returns; the pointer is valid only during that call.
    /// `open` and `upgrade` can block for up to the gate's hold time, so call this off the connection's queue.
    public func handle(_ request: ModuleRequest, session: ModuleSession,
                       deliver: (UnsafeRawBufferPointer) -> Void = { _ in }) -> ModuleReply {
        handleAuthenticated(request, session: session) { bytes, _ in deliver(bytes) }
    }

    /// Reports the generation of a successful open. Reads borrow the locked bytes for the duration of delivery.
    /// The callback must not call the grant table or access the same grant again.
    public func handleAuthenticated(_ request: ModuleRequest, session: ModuleSession, expectedGeneration: UUID? = nil,
                                    opened: (UUID) -> Void = { _ in },
                                    deliver: (UnsafeRawBufferPointer, UUID) throws -> Void) -> ModuleReply {
        AuditCaller.$role.withValue(.fileSystem) {
            switch request {
            case .hello:
                return .hello(version: Self.protocolVersion)
            case .attributes(let path):
                return reply(node(path))
            case .lookup(let directory, let name):
                guard let path = ModulePath.child(of: directory, named: name) else { return .failure(errno: ENOENT) }
                return reply(node(path))
            case .list(let directory):
                return list(directory)
            case .open(let path, let caller, let write, _):
                return open(path, caller: caller, write: write, session: session, opened: opened)
            case .read(let path, let offset, let length):
                return read(path, offset: offset, length: length, session: session, expectedGeneration: expectedGeneration, deliver: deliver)
            case .close(let path, let caller):
                if let handle = session.take(path) { volume.release(handle: handle) }
                if let fileID = fileID(path) {
                    audit?.record(.close, file: volume.catalog.displayPath(fileID: fileID), ["uid": .number(Double(caller.realUID))])
                }
                return .closed
            }
        }
    }

    /// Releases every item of a module connection that went away.
    public func end(_ session: ModuleSession) {
        for handle in session.takeAll() { volume.release(handle: handle) }
    }

    /// The uid that the gate checks: the real uid, or the effective uid when only that one differs from the owner.
    public func gateUID(_ caller: ModuleCaller) -> uid_t {
        caller.realUID != ownerUID ? caller.realUID : caller.effectiveUID
    }

    private func reply(_ result: Result<ModuleNode, Errno>) -> ModuleReply {
        switch result {
        case .success(let node): .node(node)
        case .failure(let error): .failure(errno: error.rawValue)
        }
    }

    func fileID(_ path: String) -> String? {
        if case .file(_, let file) = volume.resolve(path) { return file.id }
        return nil
    }

    func node(_ path: String) -> Result<ModuleNode, Errno> {
        volume.attributes(path: path).map { attributes in
            ModuleNode(
                path: path,
                kind: attributes.kind == .directory ? .directory : .file,
                fileID: fileID(path),
                size: UInt64(attributes.size),
                permissions: attributes.permissions,
                linkCount: UInt32(attributes.linkCount),
                modified: attributes.time.timeIntervalSince1970
            )
        }
    }

    private func list(_ directory: String) -> ModuleReply {
        switch volume.directoryEntries(path: directory) {
        case .failure(let error):
            return .failure(errno: error.rawValue)
        case .success(let names):
            var entries: [ModuleEntry] = []
            for name in names where name != "." && name != ".." {
                guard let path = ModulePath.child(of: directory, named: name), case .success(let node) = node(path) else { continue }
                entries.append(ModuleEntry(name: name, node: node))
            }
            return .entries(entries)
        }
    }

    private func open(_ path: String, caller: ModuleCaller, write: Bool, session: ModuleSession, opened: (UUID) -> Void) -> ModuleReply {
        guard let ticket = session.beginOpen(path) else { return .failure(errno: ECANCELED) }
        switch volume.openWithGeneration(path: path, flags: write ? O_RDWR : O_RDONLY, callerUID: gateUID(caller)) {
        case .failure(let error):
            _ = session.finishOpen(path, ticket: ticket, handle: nil)
            return .failure(errno: error.rawValue)
        case .success(let item):
            switch session.finishOpen(path, ticket: ticket, handle: item.handle) {
            case .failure(let error):
                volume.release(handle: item.handle)
                return .failure(errno: error.rawValue)
            case .success(let previous):
                if let previous { volume.release(handle: previous) }
                opened(item.generation)
                return .opened
            }
        }
    }

    private func read(_ path: String, offset: Int64, length: Int, session: ModuleSession, expectedGeneration: UUID?,
                      deliver: (UnsafeRawBufferPointer, UUID) throws -> Void) -> ModuleReply {
        guard let handle = session.handle(for: path) else { return .failure(errno: EACCES) }
        guard let start = Int(exactly: offset) else { return .failure(errno: EINVAL) }
        switch volume.withReadBytes(handle: handle, offset: start, length: min(length, ModuleWire.maxReadLength),
                                    expectedGeneration: expectedGeneration, deliver: deliver) {
        case .failure(let error):
            return .failure(errno: error.rawValue)
        case .success(let count):
            return .bytes(count: count)
        }
    }
}
