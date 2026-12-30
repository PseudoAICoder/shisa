import Darwin
import Foundation
import Synchronization
import System

/// Attributes of one node of the mounted volume.
public struct NodeAttributes: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case directory
        case file
    }

    public var kind: Kind
    public var permissions: UInt16
    public var size: Int
    public var linkCount: Int
    public var time: Date
}

/// The mounted volume's behaviour (spec 4.6), independent of the FSKit module: layout `/<link id>/<name>` for each link of an
/// active file plus `/.metadata_never_index`, attributes from the store, opens through the gate, reads from live grants
/// only.
public final class VaultVolume: Sendable {
    public static let neverIndexName = ".metadata_never_index"

    struct Target: Sendable {
        let fileID: String?
        let generation: UUID
        var endOnLock = true
    }

    struct Handles {
        var next: UInt64 = 1
        var open: [UInt64: Target] = [:]

        mutating func insert(_ target: Target) -> Result<UInt64, Errno> {
            guard next < .max else { return .failure(Errno(rawValue: EMFILE)) }
            let handle = next
            next += 1
            open[handle] = target
            return .success(handle)
        }
    }

    private let paths: VaultPaths
    private let grants: GrantTable
    private let gate: Gate
    private let created: Date
    private let catalogState: Mutex<VaultCatalog>
    private let handles = Mutex(Handles())
    private let locator: LinkLocator

    public init(paths: VaultPaths, catalog: VaultCatalog, grants: GrantTable, gate: Gate, created: Date = Date()) {
        self.paths = paths
        self.grants = grants
        self.gate = gate
        self.created = created
        self.catalogState = Mutex(catalog)
        self.locator = LinkLocator(paths: paths)
    }

    /// Swaps in a reloaded catalog and returns the ids of files that are no longer active in it.
    @discardableResult
    public func replaceCatalog(_ newCatalog: VaultCatalog) -> [String] {
        catalogState.withLock { current in
            let remaining = Set(newCatalog.files.filter { $0.state == .active }.map(\.id))
            let removed = current.files.filter { $0.state == .active }.map(\.id).filter { !remaining.contains($0) }
            current = newCatalog
            return removed
        }
    }

    public var catalog: VaultCatalog {
        catalogState.withLock { $0 }
    }

    public func attributes(path: String) -> Result<NodeAttributes, Errno> {
        switch resolve(path) {
        case .root(let count):
            return .success(NodeAttributes(kind: .directory, permissions: 0o700, size: 0, linkCount: 2 + count, time: created))
        case .neverIndex:
            return .success(NodeAttributes(kind: .file, permissions: 0o400, size: 0, linkCount: 1, time: created))
        case .directory(_, let file):
            return .success(NodeAttributes(kind: .directory, permissions: 0o700, size: 0, linkCount: 2, time: file.added))
        case .file(_, let file):
            return .success(NodeAttributes(kind: .file, permissions: Self.filePermissions(file.mode), size: file.size,
                                           linkCount: 1, time: file.added))
        case .missing:
            return .failure(.noSuchFileOrDirectory)
        }
    }

    public func directoryEntries(path: String) -> Result<[String], Errno> {
        switch resolve(path) {
        case .root:
            return .success([".", "..", Self.neverIndexName] + catalog.activeLinks.map(\.id))
        case .directory(_, let file):
            return .success([".", "..", file.name])
        case .neverIndex, .file:
            return .failure(.notDirectory)
        case .missing:
            return .failure(.noSuchFileOrDirectory)
        }
    }

    /// Opens `path` for reading. Protected files go through the gate; the returned handle is the only way to read.
    public func open(path: String, flags: Int32, callerUID: uid_t) -> Result<UInt64, Errno> {
        openWithGeneration(path: path, flags: flags, callerUID: callerUID).map { $0.handle }
    }

    func cancelAbandonedOpens() {
        gate.cancelAbandonedOpens()
    }

    func openWithGeneration(path: String, flags: Int32, callerUID: uid_t,
                            canPrompt: @escaping @Sendable () -> Bool = { true }) -> Result<(handle: UInt64, generation: UUID), Errno> {
        let epoch = grants.approvalEpoch
        let target: Target
        let readOnly = flags & O_ACCMODE == O_RDONLY && flags & (O_TRUNC | O_CREAT | O_APPEND) == 0
        switch resolve(path) {
        case .missing:
            return .failure(.noSuchFileOrDirectory)
        case .root, .directory:
            return .failure(.isDirectory)
        case .neverIndex:
            guard readOnly else { return .failure(.readOnlyFileSystem) }
            target = Target(fileID: nil, generation: UUID())
        case .file(let link, let file):
            guard readOnly else { return .failure(.readOnlyFileSystem) }
            let reference = FileRef(id: file.id, path: locator.currentPath(link, name: file.name), groups: file.groups)
            let decision = gate.authorize(reference, callerUID: callerUID, epoch: epoch, canPrompt: canPrompt) { [self] in companions(of: file.id) }
            guard case .granted(let generation) = decision, let grant = grants.liveEntry(file.id),
                  grant.generation == generation else {
                return .failure(.permissionDenied)
            }
            target = Target(fileID: file.id, generation: generation, endOnLock: grant.endOnLock)
        }
        return handles.withLock { $0.insert(target) }.map { ($0, target.generation) }
    }

    /// The companions of `fileID` in the current catalog, each at the current path of its first link.
    func companions(of fileID: String) -> Companions {
        let catalog = catalog
        let set = catalog.companions(of: [fileID])
        return Companions(files: set.members.map { member in
            let path = catalog.links(of: member.file.id).first.map { locator.currentPath($0, name: member.file.name) } ?? member.file.name
            return FileRef(id: member.file.id, path: path, groups: member.file.groups)
        }, groups: set.groups)
    }

    /// Copies up to `buffer.count` bytes at `offset` into `buffer`, only on a handle from `open` and only while the
    /// file's grant is live. Returns the number of bytes copied; never pads.
    public func read(handle: UInt64, offset: Int, into buffer: UnsafeMutableRawBufferPointer) -> Result<Int, Errno> {
        withReadBytes(handle: handle, offset: offset, length: buffer.count, expectedGeneration: nil) { bytes, _ in
            if !bytes.isEmpty { buffer.copyMemory(from: bytes) }
        }
    }

    func withReadBytes(handle: UInt64, offset: Int, length: Int, expectedGeneration: UUID?,
                       deliver: (UnsafeRawBufferPointer, UUID) throws -> Void) -> Result<Int, Errno> {
        guard offset >= 0, length >= 0 else { return .failure(.invalidArgument) }
        guard let target = handles.withLock({ $0.open[handle] }),
              expectedGeneration == nil || expectedGeneration == target.generation else { return .failure(.permissionDenied) }

        func send(_ bytes: UnsafeRawBufferPointer) -> Result<Int, Errno> {
            guard handles.withLock({ $0.open[handle] != nil }) else { return .failure(.permissionDenied) }
            do {
                try deliver(bytes, target.generation)
                return .success(bytes.count)
            } catch let error as Errno {
                return .failure(error)
            } catch is CancellationError {
                return .failure(Errno(rawValue: ECANCELED))
            } catch {
                return .failure(Errno(rawValue: EIO))
            }
        }

        guard let id = target.fileID else { return send(UnsafeRawBufferPointer(start: nil, count: 0)) }
        return grants.withLiveBytes(id, generation: target.generation) { content in
            guard !target.endOnLock || !gate.screenLocked else { return .failure(.permissionDenied) }
            let start = min(offset, content.count)
            let end = start + min(length, content.count - start)
            return send(UnsafeRawBufferPointer(rebasing: content[start..<end]))
        } ?? .failure(.permissionDenied)
    }

    public func release(handle: UInt64) {
        _ = handles.withLock { $0.open.removeValue(forKey: handle) }
    }

    public var openHandleCount: Int {
        handles.withLock { $0.open.count }
    }

    enum Node {
        case root(entryCount: Int)
        case neverIndex
        case directory(VaultLink, VaultFile)
        case file(VaultLink, VaultFile)
        case missing
    }

    func resolve(_ path: String) -> Node {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return catalogState.withLock { catalog in
            func activeLink(_ id: String) -> (VaultLink, VaultFile)? {
                guard let link = catalog.link(id: id), let file = catalog.file(id: link.fileID), file.state == .active else {
                    return nil
                }
                return (link, file)
            }
            switch parts.count {
            case 0:
                return .root(entryCount: catalog.activeLinks.count)
            case 1 where parts[0] == Self.neverIndexName:
                return .neverIndex
            case 1:
                return activeLink(parts[0]).map(Node.directory) ?? .missing
            case 2:
                guard let (link, file) = activeLink(parts[0]), file.name == parts[1] else { return .missing }
                return .file(link, file)
            default:
                return .missing
            }
        }
    }

    static func filePermissions(_ mode: UInt16) -> UInt16 {
        (mode & 0o700) | 0o400
    }
}
