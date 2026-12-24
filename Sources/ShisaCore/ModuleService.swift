import Darwin
import Foundation
import ShisaFSProtocol
import Synchronization
import System

/// The items that one module connection has open, by path. `open` and `upgrade` that pass the gate add the path;
/// `close` removes it. A read needs an open item and a live grant.
public final class ModuleSession: Sendable {
    private let handles = Mutex<[String: UInt64]>([:])

    public init() {}

    func keep(_ handle: UInt64, for path: String) -> UInt64? {
        handles.withLock { handles in
            let previous = handles[path]
            handles[path] = handle
            return previous
        }
    }

    func handle(for path: String) -> UInt64? {
        handles.withLock { $0[path] }
    }

    func take(_ path: String) -> UInt64? {
        handles.withLock { $0.removeValue(forKey: path) }
    }

    func takeAll() -> [UInt64] {
        handles.withLock { handles in
            defer { handles = [:] }
            return Array(handles.values)
        }
    }

    public var openPaths: [String] {
        handles.withLock { $0.keys.sorted() }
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

    /// Answers one request. For a read, `deliver` gets the bytes before this returns; the buffer is zeroed after.
    /// `open` and `upgrade` can block for up to the gate's hold time, so call this off the connection's queue.
    public func handle(_ request: ModuleRequest, session: ModuleSession,
                       deliver: (UnsafeRawBufferPointer) -> Void = { _ in }) -> ModuleReply {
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
                return open(path, caller: caller, write: write, session: session)
            case .read(let path, let offset, let length):
                return read(path, offset: offset, length: length, session: session, deliver: deliver)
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

    private func open(_ path: String, caller: ModuleCaller, write: Bool, session: ModuleSession) -> ModuleReply {
        switch volume.open(path: path, flags: write ? O_RDWR : O_RDONLY, callerUID: gateUID(caller)) {
        case .failure(let error):
            return .failure(errno: error.rawValue)
        case .success(let handle):
            if let previous = session.keep(handle, for: path) { volume.release(handle: previous) }
            return .opened
        }
    }

    private func read(_ path: String, offset: Int64, length: Int, session: ModuleSession,
                      deliver: (UnsafeRawBufferPointer) -> Void) -> ModuleReply {
        guard let handle = session.handle(for: path) else { return .failure(errno: EACCES) }
        guard offset >= 0, length >= 0 else { return .failure(errno: EINVAL) }
        var buffer = [UInt8](repeating: 0, count: min(length, ModuleWire.maxReadLength))
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let result = buffer.withUnsafeMutableBytes { volume.read(handle: handle, offset: Int(offset), into: $0) }
        switch result {
        case .failure(let error):
            return .failure(errno: error.rawValue)
        case .success(let count):
            buffer.withUnsafeBytes { deliver(UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            return .bytes(count: count)
        }
    }
}
