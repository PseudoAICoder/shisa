import Darwin
import Foundation

public enum VaultStoreError: Error, Equatable, Sendable {
    case notRegularFile(String)
    case tooLarge(String)
    case alreadyProtected(String)
    case onMount(String)
    case notProtected(String)
    case fileChanged(String)
    case verificationFailed(String)
    case fileDeleted(String)
    case fileActive(String)
    case noLink(String)
    case notFolder(String)
    case folderIsLink(String)
    case folderNotAllowed(String)
    case alreadyWatched(String)
    case notWatched(String)
    case pathTaken(String)
    case folderMissing(String)
    case hardLinked(String)
}

enum CrashPoint: Equatable, Sendable, CaseIterable {
    case stored
    case verified
    case originalZeroed
    case tempLinkCreated
    case linked
}

struct InjectedFault: Error {
    let step: CrashPoint
}

/// A file and its links, as the CLI shows them.
public struct FileEntry: Codable, Equatable, Sendable {
    public var file: VaultFile
    public var links: [VaultLink]

    public init(file: VaultFile, links: [VaultLink]) {
        self.file = file
        self.links = links
    }

    public var displayPath: String { links.first?.path ?? file.name }
}

public struct RepairReport: Equatable, Sendable {
    public var completed: [String] = []
    public var discarded: [String] = []
    public var removedFiles: [String] = []

    public var isEmpty: Bool { completed.isEmpty && discarded.isEmpty && removedFiles.isEmpty }
}

/// Protects files and changes their links (spec 4.4a, 4.9). Encrypts with public keys only, so nothing here prompts.
public struct VaultStore: Sendable {
    public static let maxFileSize = 2_000_000
    public static let maxFileSizeText = "\(maxFileSize / 1_000_000) MB"

    public let paths: VaultPaths
    public let database: VaultDatabase
    var faultInjector: (@Sendable (CrashPoint) throws -> Void)?

    public init(paths: VaultPaths, database: VaultDatabase) {
        self.paths = paths
        self.database = database
    }

    public var recipients: RecipientPublicKeys { database.recipients }

    private var locator: LinkLocator { LinkLocator(paths: paths) }

    private func checkpoint(_ step: CrashPoint) throws {
        guard let faultInjector else { return }
        do {
            try faultInjector(step)
        } catch {
            throw InjectedFault(step: step)
        }
    }

    public func entry(fileID: String) throws -> FileEntry {
        let catalog = try database.catalog()
        guard let file = catalog.file(id: fileID) else { throw VaultDatabaseError.fileNotFound(fileID) }
        return FileEntry(file: file, links: catalog.links(of: fileID))
    }

    /// Spec 4.9 `protect`: refuse, read and encrypt, insert the file and link rows in one transaction, verify, zero the
    /// original and replace it with the link, record the link's device and inode. On failure nothing is changed.
    /// A link of a deleted file at the same path is removed in the insert transaction; the deleted file stays.
    /// With `expected`, the opened file must have that stamp, or the protect fails with `fileChanged` before it reads.
    public func protect(_ url: URL, groups: [String] = [], expected: FileStamp? = nil, now: Date = Date()) throws -> FileEntry {
        let target = url.standardizedFileURL
        let tildePath = paths.tildePath(target)
        let catalog = try database.catalog()
        try refuseUnprotectable(target, tildePath: tildePath, catalog: catalog)

        let pathString = target.path(percentEncoded: false)
        let fd = open(pathString, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw VaultStoreError.notRegularFile(tildePath) }
            throw FileIOError.posix(operation: "open", path: pathString, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileIOError.posix(operation: "fstat", path: pathString, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw VaultStoreError.notRegularFile(tildePath) }
        guard info.st_size <= Self.maxFileSize else { throw VaultStoreError.tooLarge(tildePath) }
        guard info.st_nlink <= 1 else { throw VaultStoreError.hardLinked(tildePath) }
        if let expected, FileStamp(info) != expected { throw VaultStoreError.fileChanged(tildePath) }
        let plaintext = try readAll(fd: fd, size: Int(info.st_size), path: pathString)
        defer { plaintext.wipe() }

        let fileID = Self.freshID { catalog.file(id: $0) != nil }
        let linkID = Self.freshID { catalog.link(id: $0) != nil || $0 == fileID }
        let file = VaultFile(id: fileID, name: target.lastPathComponent, size: plaintext.count, mode: UInt16(info.st_mode & 0o7777),
                             groups: groups, added: now)
        let link = VaultLink(id: linkID, fileID: fileID, path: tildePath, added: now)
        let document = try plaintext.withUnsafeBytes { try StoreCrypto.seal($0, id: fileID, to: recipients) }

        let replaced = catalog.deletedLinks(path: tildePath)
        try database.insert(file: file, document: document, link: link, replacing: replaced)
        var writeFD: Int32 = -1
        defer { if writeFD >= 0 { close(writeFD) } }
        var rollback = Rollback()
        rollback.push { _ = try? database.discardUnplaced(fileID: fileID, restoring: replaced) }
        do {
            try checkpoint(.stored)
            try verify(fileID: fileID)
            try checkpoint(.verified)

            guard fstat(fd, &info) == 0, info.st_size == plaintext.count else { throw VaultStoreError.fileChanged(tildePath) }
            let originalMode = info.st_mode & 0o7777
            writeFD = try openForZeroing(pathString)
            let zeroingFD = writeFD
            rollback.push { fchmod(zeroingFD, originalMode) }
            var writeInfo = stat()
            guard fstat(zeroingFD, &writeInfo) == 0, writeInfo.st_dev == info.st_dev, writeInfo.st_ino == info.st_ino else {
                throw VaultStoreError.fileChanged(tildePath)
            }
            rollback.push { try? plaintext.withUnsafeBytes { try overwrite(fd: zeroingFD, with: $0, path: pathString) } }
            try overwriteWithZeros(fd: zeroingFD, count: plaintext.count, path: pathString)
            try checkpoint(.originalZeroed)

            let tempLink = try createTempLink(beside: target, linkID: linkID, name: file.name)
            rollback.push { Darwin.unlink(tempLink.path(percentEncoded: false)) }
            try checkpoint(.tempLinkCreated)

            try FileIO.rename(from: tempLink, to: target)
        } catch let fault as InjectedFault {
            throw fault
        } catch {
            rollback.run()
            throw error
        }
        try FileIO.fsyncDirectory(target.deletingLastPathComponent())
        try checkpoint(.linked)
        try place(linkID: linkID, at: target, name: file.name, now: now)
        return try entry(fileID: fileID)
    }

    private func place(linkID: String, at target: URL, name: String, now: Date) throws {
        let expected = paths.mountedFile(linkID: linkID, name: name).path(percentEncoded: false)
        guard let placement = locator.placement(at: target.path(percentEncoded: false), expected: expected) else {
            throw VaultStoreError.fileChanged(paths.tildePath(target))
        }
        try database.updateLink(id: linkID, path: placement.path, device: placement.device, inode: placement.inode, seen: now)
    }

    static func freshID(taken: (String) -> Bool) -> String {
        var id = VaultID.make()
        while taken(id) { id = VaultID.make() }
        return id
    }

    /// Throws the error that `protect` would give for `url` before it reads the file.
    public func checkProtectable(_ url: URL) throws {
        let target = url.standardizedFileURL
        try refuseUnprotectable(target, tildePath: paths.tildePath(target), catalog: try database.catalog())
    }

    private func refuseUnprotectable(_ target: URL, tildePath: String, catalog: VaultCatalog) throws {
        if isOnMount(target) || isOnMount(target.deletingLastPathComponent().resolvingSymlinksInPath()) {
            throw VaultStoreError.onMount(tildePath)
        }
        let pathString = target.path(percentEncoded: false)
        var info = stat()
        guard lstat(pathString, &info) == 0 else {
            throw FileIOError.posix(operation: "lstat", path: pathString, errno: errno)
        }
        if (info.st_mode & S_IFMT) == S_IFLNK {
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: pathString),
               isOnMount(URL(filePath: destination, relativeTo: target.deletingLastPathComponent()).standardizedFileURL) {
                throw VaultStoreError.alreadyProtected(tildePath)
            }
            throw VaultStoreError.notRegularFile(tildePath)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw VaultStoreError.notRegularFile(tildePath) }
        guard info.st_size <= Self.maxFileSize else { throw VaultStoreError.tooLarge(tildePath) }
        guard info.st_nlink <= 1 else { throw VaultStoreError.hardLinked(tildePath) }
        if catalog.activeLink(path: tildePath) != nil { throw VaultStoreError.alreadyProtected(tildePath) }
    }

    func isOnMount(_ url: URL) -> Bool {
        let mount = paths.mountPoint.path(percentEncoded: false).trimmingTrailingSlash
        let resolvedMount = paths.mountPoint.resolvingSymlinksInPath().path(percentEncoded: false).trimmingTrailingSlash
        let path = url.standardizedFileURL.path(percentEncoded: false).trimmingTrailingSlash
        return [mount, resolvedMount].contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Re-encrypts new content for an active file under a fresh file key. The old content is kept as a version.
    public func update(fileID: String, content: some DataProtocol, cause: VersionCause = .update,
                       now: Date = Date()) throws -> FileEntry {
        guard let file = try database.file(id: fileID) else { throw VaultDatabaseError.fileNotFound(fileID) }
        guard file.state == .active else { throw VaultStoreError.fileDeleted(fileID) }
        guard content.count <= Self.maxFileSize else { throw VaultStoreError.tooLarge(file.name) }
        let document = try StoreCrypto.seal(content, id: fileID, to: recipients)
        let change = try database.replaceContent(fileID: fileID, document: document, size: content.count, cause: cause, now: now)
        try verify(fileID: fileID)
        try verifyVersion(id: change.version.id)
        return try entry(fileID: fileID)
    }

    /// Takes in a plain file that replaced a link (spec 4.12): re-encrypts its content as an update of the link's file,
    /// then zeroes the plain file and puts the link back.
    public func reimport(_ url: URL, now: Date = Date()) throws -> FileEntry {
        let target = url.standardizedFileURL
        let tildePath = paths.tildePath(target)
        let catalog = try database.catalog()
        guard let link = catalog.activeLink(path: tildePath), let file = catalog.file(id: link.fileID) else {
            throw VaultStoreError.notProtected(tildePath)
        }
        return try reimport(target, file: file, link: link, now: now)
    }

    /// Activates the file and replaces its content in one transaction. The previous content stays as a version.
    public func revive(fileID: String, from url: URL, now: Date = Date()) throws -> FileEntry {
        let target = url.standardizedFileURL
        let current = try entry(fileID: fileID)
        guard current.file.state == .deleted else { throw VaultStoreError.fileActive(fileID) }
        guard let link = current.links.first(where: { $0.path == paths.tildePath(target) }) else {
            throw VaultStoreError.noLink(fileID)
        }
        return try reimport(target, file: current.file, link: link, now: now)
    }

    private func reimport(_ target: URL, file: VaultFile, link: VaultLink, now: Date) throws -> FileEntry {
        let tildePath = paths.tildePath(target)
        let pathString = target.path(percentEncoded: false)
        let fd = open(pathString, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw VaultStoreError.alreadyProtected(tildePath) }
            throw FileIOError.posix(operation: "open", path: pathString, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileIOError.posix(operation: "fstat", path: pathString, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw VaultStoreError.notRegularFile(tildePath) }
        guard info.st_size <= Self.maxFileSize else { throw VaultStoreError.tooLarge(tildePath) }
        guard info.st_nlink <= 1 else { throw VaultStoreError.hardLinked(tildePath) }
        let document: StoreDocument
        do {
            let plaintext = try readAll(fd: fd, size: Int(info.st_size), path: pathString)
            defer { plaintext.wipe() }
            document = try plaintext.withUnsafeBytes { try StoreCrypto.seal($0, id: file.id, to: recipients) }
        }
        let change = try database.replaceContent(fileID: file.id, document: document, size: Int(info.st_size), cause: .reimport,
                                                 now: now, reviving: file.state == .deleted ? link : nil)
        do {
            try verify(fileID: file.id)
            try verifyVersion(id: change.version.id)
            try replaceWithLink(target, original: info, file: file, link: link, now: now)
            return try entry(fileID: file.id)
        } catch {
            if file.state == .deleted { try database.markRemoved(fileID: file.id, linkID: link.id, now: now) }
            throw error
        }
    }

    private func replaceWithLink(_ target: URL, original: stat, file: VaultFile, link: VaultLink, now: Date) throws {
        let pathString = target.path(percentEncoded: false)
        let zeroingFD = try openForZeroing(pathString)
        defer { close(zeroingFD) }
        var writeInfo = stat()
        guard fstat(zeroingFD, &writeInfo) == 0, writeInfo.st_dev == original.st_dev, writeInfo.st_ino == original.st_ino else {
            throw VaultStoreError.fileChanged(paths.tildePath(target))
        }
        try overwriteWithZeros(fd: zeroingFD, count: Int(original.st_size), path: pathString)
        let tempLink = try createTempLink(beside: target, linkID: link.id, name: file.name)
        do {
            try FileIO.rename(from: tempLink, to: target)
        } catch {
            Darwin.unlink(tempLink.path(percentEncoded: false))
            throw error
        }
        try FileIO.fsyncDirectory(target.deletingLastPathComponent())
        try place(linkID: link.id, at: target, name: file.name, now: now)
    }

    /// Records `url` as a watched folder, with `groups` for each file it takes in. Refuses the home folder, `/`, a folder on the vault mount or in the vault's
    /// own folder, a symbolic link, anything that is not a folder, and a folder that is already watched.
    public func protectFolder(_ url: URL, groups: [String] = [], now: Date = Date()) throws -> VaultFolder {
        let tildePath = try checkNewFolder(url)
        let catalog = try database.catalog()
        if catalog.folder(path: tildePath) != nil { throw VaultStoreError.alreadyWatched(tildePath) }
        let folder = VaultFolder(id: Self.freshID { id in catalog.folders.contains { $0.id == id } }, path: tildePath,
                                 groups: groups, added: now)
        try database.insert(folder: folder)
        return folder
    }

    /// Checks that `url` can become a watched folder, as `protectFolder` does, without changing anything. Returns its
    /// `~`-form path.
    @discardableResult
    public func checkNewFolder(_ url: URL) throws -> String {
        let target = url.standardizedFileURL
        let tildePath = paths.tildePath(target)
        let pathString = target.path(percentEncoded: false).trimmingTrailingSlash
        let internalFolder = [paths.supportDirectory, paths.eventIDDirectory].contains { folder in
            let root = folder.path(percentEncoded: false).trimmingTrailingSlash
            return pathString == root || pathString.hasPrefix(root + "/")
        }
        if pathString == "/" || tildePath == "~" || internalFolder {
            throw VaultStoreError.folderNotAllowed(tildePath)
        }
        if isOnMount(target) { throw VaultStoreError.onMount(tildePath) }
        var info = stat()
        guard lstat(pathString, &info) == 0 else { throw FileIOError.posix(operation: "lstat", path: pathString, errno: errno) }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: break
        case S_IFLNK: throw VaultStoreError.folderIsLink(tildePath)
        default: throw VaultStoreError.notFolder(tildePath)
        }
        if try database.catalog().folder(path: tildePath) != nil { throw VaultStoreError.alreadyWatched(tildePath) }
        return tildePath
    }

    /// Stops watching the folder at `path` (`~`-form). Its files stay protected.
    @discardableResult
    public func removeFolder(path: String) throws -> VaultFolder {
        guard let folder = try database.catalog().folder(path: path), try database.removeFolder(id: folder.id) else {
            throw VaultStoreError.notWatched(path)
        }
        return folder
    }

    public func delete(fileID: String, now: Date = Date()) throws -> FileEntry {
        try database.markDeleted(fileID: fileID, now: now)
        return try entry(fileID: fileID)
    }

    /// Makes a deleted file active again and puts its link back at its path when the link is gone. Refuses a file
    /// with no link row, a path that another file now uses, and a path whose folder is missing.
    public func undelete(fileID: String, now: Date = Date()) throws -> FileEntry {
        let current = try entry(fileID: fileID)
        guard let link = current.links.first else { throw VaultStoreError.noLink(fileID) }
        if current.file.state == .deleted { try relink(link, name: current.file.name, now: now) }
        try database.markActive(fileID: fileID, now: now)
        return try entry(fileID: fileID)
    }

    private func relink(_ link: VaultLink, name: String, now: Date) throws {
        let target = paths.expand(link.path)
        let pathString = target.path(percentEncoded: false)
        let expected = paths.mountedFile(linkID: link.id, name: name).path(percentEncoded: false)
        if locator.placement(at: pathString, expected: expected) == nil {
            var info = stat()
            guard lstat(pathString, &info) != 0 else { throw VaultStoreError.pathTaken(link.path) }
            guard FolderRules.isFolder(target.deletingLastPathComponent()) else { throw VaultStoreError.folderMissing(link.path) }
            let tempLink = try createTempLink(beside: target, linkID: link.id, name: name)
            guard renamex_np(tempLink.path(percentEncoded: false), pathString, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                Darwin.unlink(tempLink.path(percentEncoded: false))
                if code == EEXIST { throw VaultStoreError.pathTaken(link.path) }
                throw FileIOError.posix(operation: "rename", path: pathString, errno: code)
            }
            try FileIO.fsyncDirectory(target.deletingLastPathComponent())
        }
        try place(linkID: link.id, at: target, name: name, now: now)
    }

    /// Removes a deleted file's row, ciphertext and links, and the symlinks of those links that are still in place.
    public func purge(fileID: String) throws -> FileEntry {
        let removed = try entry(fileID: fileID)
        guard removed.file.state == .deleted else { throw VaultStoreError.fileActive(fileID) }
        try database.purge(fileID: fileID)
        for link in removed.links {
            if case .inPlace(let placement) = locator.locate(link, name: removed.file.name) {
                Darwin.unlink(paths.expand(placement.path).path(percentEncoded: false))
            }
        }
        return removed
    }

    /// Re-reads the stored document and checks it parses, carries `fileID`, and has both recipients.
    public func verify(fileID: String) throws {
        let document: StoreDocument
        do {
            document = try database.document(fileID: fileID)
        } catch {
            throw VaultStoreError.verificationFailed(fileID)
        }
        try verify(document, fileID: fileID)
    }

    private func verify(_ document: StoreDocument, fileID: String) throws {
        guard document.v == StoreDocument.currentVersion, document.id == fileID else {
            throw VaultStoreError.verificationFailed(fileID)
        }
        let recipients = document.recipients.filter(\.isComplete)
        guard recipients.contains(where: { $0.deviceTag != nil }),
              recipients.contains(where: { $0.type == RecipientType.recoveryMLKEMX25519 }),
              document.plaintextSize != nil
        else { throw VaultStoreError.verificationFailed(fileID) }
    }

    /// Re-reads a version's stored document and checks it parses, carries its file's id, and has both recipients.
    public func verifyVersion(id: String) throws {
        guard let (version, document) = try? database.versionDocument(id: id) else {
            throw VaultStoreError.verificationFailed(id)
        }
        try verify(document, fileID: version.fileID)
    }

    /// Finishes a `protect` that stopped after its rows were committed: a link with no device and inode yet. With a good
    /// document the original is zeroed and replaced by the link; otherwise the new rows are removed. Call at daemon start.
    public func repair(now: Date = Date()) throws -> RepairReport {
        var report = RepairReport()
        let catalog = try database.catalog()
        for link in catalog.activeLinks where !link.isPlaced {
            guard let file = catalog.file(id: link.fileID) else { continue }
            let target = paths.expand(link.path)
            removeTempLinks(beside: target, name: file.name)
            guard (try? verify(fileID: file.id)) != nil else {
                if try database.discardUnplaced(fileID: file.id) { report.discarded.append(file.id) }
                continue
            }
            let pathString = target.path(percentEncoded: false)
            let expected = paths.mountedFile(linkID: link.id, name: file.name).path(percentEncoded: false)
            if locator.placement(at: pathString, expected: expected) == nil {
                var info = stat()
                guard lstat(pathString, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) == file.size else {
                    continue
                }
                let fd = try openForZeroing(pathString)
                defer { close(fd) }
                try overwriteWithZeros(fd: fd, count: Int(info.st_size), path: pathString)
                let tempLink = try createTempLink(beside: target, linkID: link.id, name: file.name)
                try FileIO.rename(from: tempLink, to: target)
                try FileIO.fsyncDirectory(target.deletingLastPathComponent())
            }
            try place(linkID: link.id, at: target, name: file.name, now: now)
            report.completed.append(link.id)
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: paths.supportDirectory.path(percentEncoded: false))) ?? []
        where name.hasPrefix(".") && name.contains(".tmp-") {
            Darwin.unlink(paths.supportDirectory.appending(path: name).path(percentEncoded: false))
            report.removedFiles.append(name)
        }
        return report
    }

    private static func tempLinkPrefix(name: String) -> String { ".\(name).shisa-link-" }

    private func createTempLink(beside target: URL, linkID: String, name: String) throws -> URL {
        let tempLink = target.deletingLastPathComponent()
            .appending(path: Self.tempLinkPrefix(name: name) + FileIO.randomHex(byteCount: 6))
        let destination = paths.mountedFile(linkID: linkID, name: name).path(percentEncoded: false)
        guard symlink(destination, tempLink.path(percentEncoded: false)) == 0 else {
            throw FileIOError.posix(operation: "symlink", path: tempLink.path(percentEncoded: false), errno: errno)
        }
        return tempLink
    }

    private func removeTempLinks(beside target: URL, name: String) {
        let directory = target.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) else { return }
        for candidate in names where candidate.hasPrefix(Self.tempLinkPrefix(name: name)) {
            Darwin.unlink(directory.appending(path: candidate).path(percentEncoded: false))
        }
    }

    private func readAll(fd: Int32, size: Int, path: String) throws -> SecureBytes {
        let buffer = try SecureBytes(count: size)
        try buffer.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < size {
                let n = pread(fd, bytes.baseAddress! + offset, size - offset, off_t(offset))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileIOError.posix(operation: "read", path: path, errno: errno)
                }
                if n == 0 { throw VaultStoreError.fileChanged(path) }
                offset += n
            }
        }
        return buffer
    }

    private func openForZeroing(_ path: String) throws -> Int32 {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw FileIOError.posix(operation: "lstat", path: path, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw VaultStoreError.fileChanged(path) }
        if info.st_mode & S_IWUSR == 0, chmod(path, (info.st_mode & 0o7777) | S_IWUSR) != 0 {
            throw FileIOError.posix(operation: "chmod", path: path, errno: errno)
        }
        let fd = open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let openError = errno
            chmod(path, info.st_mode & 0o7777)
            throw FileIOError.posix(operation: "open", path: path, errno: openError)
        }
        return fd
    }

    private func overwriteWithZeros(fd: Int32, count: Int, path: String) throws {
        let zeros = [UInt8](repeating: 0, count: count)
        try zeros.withUnsafeBytes { try overwrite(fd: fd, with: $0, path: path) }
    }

    private func overwrite(fd: Int32, with bytes: UnsafeRawBufferPointer, path: String) throws {
        var offset = 0
        while offset < bytes.count {
            let n = pwrite(fd, bytes.baseAddress! + offset, bytes.count - offset, off_t(offset))
            if n < 0 {
                if errno == EINTR { continue }
                throw FileIOError.posix(operation: "write", path: path, errno: errno)
            }
            offset += n
        }
        guard fsync(fd) == 0 else { throw FileIOError.posix(operation: "fsync", path: path, errno: errno) }
    }
}

private struct Rollback {
    private var actions: [() -> Void] = []

    mutating func push(_ action: @escaping () -> Void) {
        actions.append(action)
    }

    func run() {
        for action in actions.reversed() { action() }
    }
}
