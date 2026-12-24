import Foundation

/// The module's items, one for each path that the kernel knows, so that a lookup of the same path gives the same item
/// and a grant end finds the items of its files. `Item` is the module's `FSItem` subclass.
public final class ModuleItemTable<Item: AnyObject>: @unchecked Sendable {
    public static var firstItemID: UInt64 { 16 }

    struct Entry {
        let id: UInt64
        let item: Item
        var node: ModuleNode
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var nextID = firstItemID
    public let rootID: UInt64

    public init(root: Item, rootID: UInt64, rootNode: ModuleNode) {
        self.rootID = rootID
        entries[ModulePath.root] = Entry(id: rootID, item: root, node: rootNode)
    }

    /// The item for `node.path`, made with `make(id)` the first time the path is seen.
    public func item(for node: ModuleNode, make: (UInt64) -> Item) -> (item: Item, id: UInt64) {
        lock.withLock {
            if var entry = entries[node.path] {
                entry.node = node
                entries[node.path] = entry
                return (entry.item, entry.id)
            }
            let id = nextID
            nextID += 1
            let item = make(id)
            entries[node.path] = Entry(id: id, item: item, node: node)
            return (item, id)
        }
    }

    public func node(path: String) -> ModuleNode? {
        lock.withLock { entries[path]?.node }
    }

    public func id(path: String) -> UInt64? {
        lock.withLock { entries[path]?.id }
    }

    /// Drops the item of `path` after the kernel reclaims it. The root stays.
    public func forget(path: String) {
        guard path != ModulePath.root else { return }
        lock.withLock { _ = entries.removeValue(forKey: path) }
    }

    public var count: Int {
        lock.withLock { entries.count }
    }

    public func fileItems() -> [Item] {
        lock.withLock {
            entries.values.filter { $0.node.kind == .file && $0.id != rootID }.sorted { $0.id < $1.id }.map(\.item)
        }
    }

    /// The file items of the files whose grants ended. FSKit refuses to revoke the root item.
    public func revokeTargets(fileIDs: [String]) -> [Item] {
        let ended = Set(fileIDs)
        return lock.withLock {
            entries.values
                .filter { $0.node.kind == .file && $0.id != rootID && $0.node.fileID.map(ended.contains) == true }
                .sorted { $0.id < $1.id }
                .map(\.item)
        }
    }
}
