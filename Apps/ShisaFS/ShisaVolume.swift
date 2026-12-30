import Foundation
import FSKit
import ShisaCore
import ShisaFSProtocol
import ShisaXPC

final class ShisaItem: FSItem {
    let path: String
    let itemID: UInt64
    let access: VolumeDataAccess.Item

    init(path: String, itemID: UInt64, access: VolumeDataAccess) {
        self.path = path
        self.itemID = itemID
        self.access = VolumeDataAccess.Item(volume: access)
        super.init()
    }
}

/// The read-only vault volume (install spec 6.3). It holds no vault keys. Each call goes to
/// `shisad`, which answers `lookup`, `getattr` and `enumerate` from its index, runs the gate for `open` and `upgrade`,
/// and serves `read` only while the file's grant is live.
final class ShisaVolume: FSVolume, FSVolume.Handler, FSVolume.PathConfOperations, FSVolume.DataCacheHandler, FSVolume.ReadWriteHandler,
    @unchecked Sendable {
    static let volumeName = BuildIdentity.productName
    static let shortName: String = {
        let attributes = Bundle.main.object(forInfoDictionaryKey: "EXAppExtensionAttributes") as? [String: Any]
        guard let name = attributes?["FSShortName"] as? String, name == BuildIdentity.current.fileSystemShortName else {
            fatalError("Missing or invalid FSShortName in Info.plist")
        }
        return name
    }()

    private let access = VolumeDataAccess()
    private let root: ShisaItem
    private let items: ModuleItemTable<ShisaItem>
    private var source: (any VolumeSource)!

    typealias SourceFactory = (@escaping @Sendable (ModuleEvent) -> Void, @escaping @Sendable () -> Void) -> any VolumeSource

    init(resource: URL, makeSource: SourceFactory) {
        root = ShisaItem(path: ModulePath.root, itemID: FSItem.Identifier.rootDirectory.rawValue, access: access)
        items = ModuleItemTable(root: root, rootID: FSItem.Identifier.rootDirectory.rawValue, rootNode: Self.fallbackRootNode())
        super.init(volumeID: FSVolume.Identifier(uuid: VolumeIdentity.uuid(forResource: resource)), volumeName: FSFileName(string: ShisaVolume.volumeName))
        source = makeSource(
            { [weak self] event in self?.handle(event) },
            { [weak self] in self?.revokeAllFiles() }
        )
    }

    private static func fallbackRootNode() -> ModuleNode {
        ModuleNode(path: ModulePath.root, kind: .directory, fileID: nil, size: 0, permissions: 0o700, linkCount: 2,
                   modified: Date().timeIntervalSince1970)
    }

    private func posix(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private func caller(_ context: FSContext) -> ModuleCaller {
        ModuleCaller(realUID: UInt32(exactly: context.realUserID) ?? .max, effectiveUID: UInt32(exactly: context.effectiveUserID) ?? .max)
    }

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        capabilities.supportsPersistentObjectIDs = true
        capabilities.supports64BitObjectIDs = true
        capabilities.supportsFastStatFS = true
        capabilities.caseFormat = .sensitive
        capabilities.doesNotSupportSettingFilePermissions = true
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        let statistics = FSStatFSResult(fileSystemTypeName: ShisaVolume.shortName)
        statistics.blockSize = 4096
        statistics.ioSize = 4096
        statistics.totalBlocks = 1
        statistics.usedBlocks = 1
        return statistics
    }

    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }

    private func attributes(of node: ModuleNode, id: UInt64) -> FSItem.Attributes {
        let attributes = FSItem.Attributes()
        attributes.uid = getuid()
        attributes.gid = getgid()
        attributes.type = node.kind == .directory ? .directory : .file
        attributes.mode = UInt32(node.kind == .directory ? S_IFDIR : S_IFREG) | UInt32(node.permissions)
        attributes.linkCount = node.linkCount
        attributes.size = node.kind == .directory ? 0 : node.size
        attributes.allocSize = attributes.size
        attributes.fileID = FSItem.Identifier(id)
        attributes.parentID = parentID(of: node.path)
        attributes.flags = 0
        let seconds = node.modified.rounded(.down)
        let time = timespec(tv_sec: Int(seconds), tv_nsec: Int((node.modified - seconds) * 1_000_000_000))
        attributes.modifyTime = time
        attributes.changeTime = time
        attributes.accessTime = time
        attributes.birthTime = time
        return attributes
    }

    private func parentID(of path: String) -> FSItem.Identifier {
        if path == ModulePath.root { return .parentOfRoot }
        let parent = ModulePath.parent(of: path)
        guard parent != ModulePath.root, let id = items.id(path: parent) else { return .rootDirectory }
        return FSItem.Identifier(id)
    }

    private func register(_ node: ModuleNode) -> (item: ShisaItem, id: UInt64) {
        items.item(for: node) { ShisaItem(path: node.path, itemID: $0, access: access) }
    }

    func mount(options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }

    func unmount(replyHandler: @escaping () -> Void) {
        replyHandler()
    }

    func synchronize(flags: FSSyncFlags, replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }

    func activateVolume(options: FSTaskOptions, replyHandler: @escaping (FSActivateResult?, (any Error)?) -> Void) {
        guard access.activate() else {
            replyHandler(nil, posix(EIO))
            return
        }
        source.open()
        replyHandler(FSActivateResult(rootItem: root), nil)
    }

    /// FSKit still sends `close` calls after `unmount`. This is the last call for the volume, so its connection ends here.
    func deactivateVolume(options: FSDeactivateOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        access.deactivate()
        source.close()
        replyHandler(nil)
    }

    func lookupItem(named name: FSFileName, in directory: FSItem, context: FSContext,
                    replyHandler: @escaping (FSLookupItemResult?, (any Error)?) -> Void) {
        guard let directory = directory as? ShisaItem, let text = name.string else {
            replyHandler(nil, posix(ENOENT))
            return
        }
        source.send(.lookup(directory: directory.path, name: text)) { [self] result in
            switch result.reply {
            case .node(let node):
                let (item, id) = register(node)
                replyHandler(FSLookupItemResult(foundItem: item, itemName: name, itemAttributes: attributes(of: node, id: id)), nil)
            case .failure(let code):
                replyHandler(nil, posix(code))
            default:
                replyHandler(nil, posix(ENOENT))
            }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) {
        if let item = item as? ShisaItem {
            access.invalidate([item.access])
            items.forget(path: item.path)
        }
        replyHandler(nil)
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, context: FSContext,
                       replyHandler: @escaping (FSGetAttributesResult?, (any Error)?) -> Void) {
        guard let item = item as? ShisaItem else {
            replyHandler(nil, posix(EIO))
            return
        }
        source.send(.attributes(path: item.path)) { [self] result in
            switch result.reply {
            case .node(let node):
                let id = register(node).id
                replyHandler(FSGetAttributesResult(attributes: attributes(of: node, id: id)), nil)
            case .failure(let code):
                replyHandler(nil, posix(code))
            default:
                if item === root, let node = items.node(path: ModulePath.root) {
                    replyHandler(FSGetAttributesResult(attributes: attributes(of: node, id: item.itemID)), nil)
                } else {
                    replyHandler(nil, posix(EIO))
                }
            }
        }
    }

    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, context: FSContext,
                       replyHandler: @escaping (FSSetAttributesResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
                            attributes wanted: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker, context: FSContext,
                            replyHandler: @escaping (FSEnumerateDirectoryResult?, (any Error)?) -> Void) {
        guard let directory = directory as? ShisaItem else {
            replyHandler(nil, posix(ENOTDIR))
            return
        }
        source.send(.list(directory: directory.path)) { [self] result in
            var listed: [ModuleEntry]
            switch result.reply {
            case .entries(let entries):
                listed = entries
            case .failure(let code):
                replyHandler(nil, posix(code))
                return
            default:
                guard directory === root else {
                    replyHandler(nil, posix(EIO))
                    return
                }
                listed = []
            }
            var rows: [(name: String, kind: FSItem.ItemType, id: FSItem.Identifier, attributes: FSItem.Attributes?)] = []
            if wanted == nil {
                rows.append((".", .directory, FSItem.Identifier(directory.itemID), nil))
                rows.append(("..", .directory, parentID(of: directory.path), nil))
            }
            for entry in listed {
                let (_, id) = register(entry.node)
                rows.append((entry.name, entry.node.kind == .directory ? .directory : .file, FSItem.Identifier(id),
                             wanted == nil ? nil : attributes(of: entry.node, id: id)))
            }
            var index = Int(cookie.rawValue)
            while index < rows.count {
                let row = rows[index]
                let packed = packer.packEntry(name: FSFileName(string: row.name), itemType: row.kind, itemID: row.id,
                                              nextCookie: FSDirectoryCookie(rawValue: UInt64(index + 1)), attributes: row.attributes)
                if !packed { break }
                index += 1
            }
            replyHandler(FSEnumerateDirectoryResult(verifier: 1), nil)
        }
    }

    func readSymbolicLink(_ item: FSItem, context: FSContext, replyHandler: @escaping (FSReadSymlinkResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EINVAL))
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, in directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest,
                    context: FSContext, replyHandler: @escaping (FSCreateItemResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    func createSymbolicLink(named name: FSFileName, in directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest,
                            linkContents contents: FSFileName, context: FSContext,
                            replyHandler: @escaping (FSCreateSymlinkResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    func createLink(to item: FSItem, named name: FSFileName, in directory: FSItem, context: FSContext,
                    replyHandler: @escaping (FSCreateLinkResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName,
                    inDirectory destinationDirectory: FSItem, overItem: FSItem?, context: FSContext,
                    replyHandler: @escaping (FSRenameItemResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, from directory: FSItem, context: FSContext,
                    replyHandler: @escaping (FSRemoveItemResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    func open(_ item: FSItem, modes: FSVolume.OpenModes, cacheMode: FSVolume.DataCacheMode, context: FSContext,
              replyHandler: @escaping (FSOpenItemResult?, (any Error)?) -> Void) {
        guard !modes.contains(.write) else {
            replyHandler(nil, posix(EROFS))
            return
        }
        gate(item, kind: .open, context: context) { [self] error in
            guard let error else {
                replyHandler(FSOpenItemResult(grantedCoherency: .noCache), nil)
                downgrade(item)
                return
            }
            replyHandler(nil, error)
        }
    }

    func upgrade(_ item: FSItem, cacheMode: FSVolume.DataCacheMode, context: FSContext,
                 replyHandler: @escaping (FSUpgradeItemResult?, (any Error)?) -> Void) {
        guard cacheMode != .readWriteWithCache else {
            replyHandler(nil, posix(EROFS))
            return
        }
        gate(item, kind: .upgrade, context: context) { [self] error in
            guard let error else {
                replyHandler(FSUpgradeItemResult(grantedCoherency: .noCache), nil)
                downgrade(item)
                return
            }
            replyHandler(nil, error)
        }
    }

    private func gate(_ item: FSItem, kind: ModuleOpenKind, context: FSContext, completion: @escaping ((any Error)?) -> Void) {
        guard let item = item as? ShisaItem, let node = items.node(path: item.path) else {
            completion(posix(EIO))
            return
        }
        if node.kind == .directory {
            completion(item.access.beginRequest() == nil ? posix(EACCES) : nil)
            return
        }
        guard let request = item.access.beginOpen() else {
            completion(posix(EACCES))
            return
        }
        source.send(.open(path: item.path, caller: caller(context), write: false, kind: kind)) { [self] result in
            let accepted = request.finish(grant: result.reply == .opened ? result.generation : nil)
            if case .failure(let code) = result.reply {
                completion(posix(code))
            } else {
                completion(accepted ? nil : posix(EACCES))
            }
        }
    }

    /// After each `open` or `upgrade` reply, `.update` to `noCache` makes the next `open(2)` of the item by
    /// any process reach the module as `upgrade`, so each open passes the gate.
    private func downgrade(_ item: FSItem) {
        guard let item = item as? ShisaItem, items.node(path: item.path)?.kind == .file else { return }
        setNoCache(for: item, action: .update)
    }

    func close(_ item: FSItem, context: FSContext, replyHandler: @escaping () -> Void) {
        defer { replyHandler() }
        guard let item = item as? ShisaItem, items.node(path: item.path)?.kind == .file else { return }
        access.invalidate([item.access])
        source.send(.close(path: item.path, caller: caller(context))) { _ in }
    }

    func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (FSReadFileResult?, (any Error)?) -> Void) {
        guard let item = item as? ShisaItem else {
            replyHandler(nil, posix(EIO))
            return
        }
        guard offset >= 0, length >= 0 else {
            replyHandler(nil, posix(EINVAL))
            return
        }
        guard let request = item.access.beginRequest(), request.grant != nil else {
            replyHandler(nil, posix(EACCES))
            return
        }
        let wanted = min(length, buffer.length, ModuleWire.maxReadLength)
        source.send(.read(path: item.path, offset: Int64(offset), length: wanted)) { [self] result in
            do {
                let response = try readResult(result, for: item, request: request, wanted: wanted, into: buffer)
                replyHandler(response, nil)
            } catch {
                replyHandler(nil, error)
            }
        }
    }

    private func readResult(_ result: ModuleAnswer, for item: ShisaItem, request: VolumeDataAccess.Request, wanted: Int,
                            into buffer: FSMutableFileDataBuffer) throws -> FSReadFileResult {
        defer { result.bytes?.wipe() }
        switch result.reply {
        case .bytes(let count):
            guard let grant = request.grant, result.generation == grant else { throw posix(EACCES) }
            guard let bytes = result.bytes, count >= 0, count <= wanted, count == bytes.count else { throw posix(EIO) }
            let node = items.node(path: item.path) ?? ModuleNode(path: item.path, kind: .file, fileID: nil, size: 0, permissions: 0o400,
                                                                 linkCount: 1, modified: 0)
            guard let response = FSReadFileResult(bytesRead: count, itemAttributes: attributes(of: node, id: item.itemID))
            else { throw posix(EIO) }
            do {
                guard let response = try request.complete({
                    if count > 0 {
                        try bytes.withUnsafeBytes { source in
                            try buffer.withUnsafeMutableBytes { destination in
                                guard destination.count >= count else { throw posix(EIO) }
                                UnsafeMutableRawBufferPointer(rebasing: destination[..<count]).copyMemory(from: source)
                            }
                        }
                    }
                    return response
                }) else { throw posix(EACCES) }
                return response
            } catch is SecureBytesError {
                throw posix(EIO)
            }
        case .failure(let code):
            throw posix(code)
        default:
            throw posix(EACCES)
        }
    }

    func write(contents: Data, to item: FSItem, at offset: off_t, replyHandler: @escaping (FSWriteFileResult?, (any Error)?) -> Void) {
        replyHandler(nil, posix(EROFS))
    }

    private func handle(_ event: ModuleEvent) {
        switch event {
        case .grantsEnded(let fileIDs, let generations):
            let revoked = Set(generations)
            revoke(items.revokeTargets(fileIDs: fileIDs).filter { $0.access.revoke(revoked) })
        }
    }

    private func revokeAllFiles() {
        access.invalidateAll()
        revoke(items.fileItems())
    }

    /// `revoke` reclaims items that no process holds open. Reads on open descriptors end because the daemon
    /// answers them with `EACCES` once the grant ended.
    private func revoke(_ targets: [ShisaItem]) {
        for item in targets {
            setNoCache(for: item, action: .revoke)
        }
    }

    private func setNoCache(for item: ShisaItem, action: FSVolume.KernelCacheCoherencyAction) {
        if let error = access.applyCacheChange({
            setCacheState(for: item, cacheMode: .none, coherencyType: .noCache, action: action)
        }) {
            source.close()
            log.error("cache state change \(action.rawValue) for \(item.path, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }
}
