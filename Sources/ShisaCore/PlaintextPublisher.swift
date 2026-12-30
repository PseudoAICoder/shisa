import Darwin
import Foundation

package struct PlaintextPublisher {
    package struct SavedItem: Error {
        package let path: String
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }

        init(_ fd: Int32, path: String) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw FileIOError.posix(operation: "fstat", path: path, errno: errno) }
            self.init(info)
        }

        func matches(_ folder: Int32, _ name: String, flags: Int32 = AT_SYMLINK_NOFOLLOW) -> Bool {
            var info = stat()
            return fstatat(folder, name, &info, flags) == 0 && self == Identity(info)
        }
    }

    private let path: String
    private let directory: String
    private let name: String
    private let parent: Identity
    private let link: LinkPlacement?
    private let destination: String

    package init(path: String, paths: VaultPaths, replacing link: LinkPlacement?, destination: String) throws {
        let url = paths.expand(path)
        self.path = path
        directory = url.deletingLastPathComponent().path(percentEncoded: false)
        name = url.lastPathComponent
        self.link = link
        self.destination = destination
        guard link == nil || link?.path == path, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.utf8.contains(0), !directory.utf8.contains(0) else { throw VaultStoreError.fileChanged(path) }
        let folder = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw FileIOError.posix(operation: "open", path: directory, errno: errno) }
        defer { close(folder) }
        parent = try Identity(folder, path: directory)
        try verifyEntry(in: folder, named: name)
    }

    private func verifyEntry(in folder: Int32, named entry: String) throws {
        var info = stat()
        if fstatat(folder, entry, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT && link == nil { return }
            throw VaultStoreError.fileChanged(path)
        }
        guard let link, info.st_mode & S_IFMT == S_IFLNK, Int64(info.st_dev) == link.device,
              Int64(bitPattern: info.st_ino) == link.inode else { throw VaultStoreError.fileChanged(path) }
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = readlinkat(folder, entry, &bytes, bytes.count)
        guard length > 0, length < bytes.count,
              String(decoding: bytes.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self) == destination
        else { throw VaultStoreError.fileChanged(path) }
    }

    private func verifyParent() throws {
        guard parent.matches(AT_FDCWD, directory, flags: 0) else { throw VaultStoreError.fileChanged(path) }
    }

    private func withFolder<T>(_ body: (Int32) throws -> T) throws -> T {
        let folder = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw VaultStoreError.fileChanged(path) }
        defer { close(folder) }
        guard try Identity(folder, path: directory) == parent else { throw VaultStoreError.fileChanged(path) }
        try verifyEntry(in: folder, named: name)
        return try body(folder)
    }

    private struct VolumeInfo {
        var length: UInt32 = 0
        var attributes = vol_capabilities_attr_t()
    }

    package func validate() throws {
        try withFolder { folder in
            var request = attrlist()
            request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            request.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_CAPABILITIES)
            var info = VolumeInfo()
            guard fgetattrlist(folder, &request, &info, MemoryLayout<VolumeInfo>.size, 0) == 0 else {
                throw FileIOError.posix(operation: "fgetattrlist", path: directory, errno: errno)
            }
            let required = UInt32(link == nil ? VOL_CAP_INT_RENAME_EXCL : VOL_CAP_INT_RENAME_SWAP)
            guard info.length == MemoryLayout<VolumeInfo>.size,
                  info.attributes.valid.1 & info.attributes.capabilities.1 & required == required else {
                throw FileIOError.posix(operation: "renameatx_np", path: path, errno: ENOTSUP)
            }
        }
    }

    package enum Outcome {
        case complete
        case cleanupFailed(String)
        case syncFailed
    }

    private struct Stage {
        let folder: Int32
        let work: Int32
        let name: String
        let path: String
        let identity: Identity

        func validate() throws {
            guard identity.matches(folder, name) else { throw VaultStoreError.fileChanged(path) }
        }

        func remove() -> Bool {
            identity.matches(folder, name) && unlinkat(folder, name, AT_REMOVEDIR) == 0
        }
    }

    private func createStage(in folder: Int32) throws -> Stage {
        let prefix = name.utf8.count <= 160 ? name : "file"
        let stage = ".\(prefix).shisa-unprotect-\(UUID().uuidString)"
        guard mkdirat(folder, stage, FileIO.directoryMode) == 0 else {
            throw FileIOError.posix(operation: "mkdirat", path: path, errno: errno)
        }
        let work = openat(folder, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard work >= 0 else { throw FileIOError.posix(operation: "openat", path: path, errno: errno) }
        var info = stat()
        guard fstat(work, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == FileIO.directoryMode else {
            close(work)
            throw VaultStoreError.fileChanged(path)
        }
        return Stage(folder: folder, work: work, name: stage, path: FolderRules.parent(of: path) + "/" + stage, identity: Identity(info))
    }

    package func publish(_ plaintext: SecureBytes, checkAccess: () throws -> Void) throws -> Outcome {
        defer { plaintext.wipe() }
        try checkAccess()
        return try withFolder { folder in
            let stage = try createStage(in: folder)
            defer { close(stage.work) }
            do {
                try checkAccess()
                try verifyParent()
                try stage.validate()
                try writeAndInstall(plaintext, in: stage, checkAccess: checkAccess)
            } catch {
                _ = stage.remove()
                throw error
            }
            if link != nil, (try? verifyEntry(in: stage.work, named: "plain")) != nil {
                unlinkat(stage.work, "plain", 0)
            }
            let cleaned = stage.remove()
            guard fsync(folder) == 0 else { return .syncFailed }
            return cleaned ? .complete : .cleanupFailed(stage.path)
        }
    }

    private func install(_ plain: Identity, from stage: Stage, checkAccess: () throws -> Void) throws {
        try checkAccess()
        try verifyParent()
        try stage.validate()
        guard plain.matches(stage.work, "plain") else { throw VaultStoreError.fileChanged(path) }
        try verifyEntry(in: stage.folder, named: name)
        let flags = UInt32(link == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renameatx_np(stage.work, "plain", stage.folder, name, flags) == 0 else {
            throw FileIOError.posix(operation: "renameatx_np", path: path, errno: errno)
        }
        do {
            if link != nil { try verifyEntry(in: stage.work, named: "plain") }
            try stage.validate()
            try verifyParent()
            guard plain.matches(stage.folder, name) else { throw VaultStoreError.fileChanged(path) }
        } catch {
            let restored = plain.matches(stage.folder, name)
                && renameatx_np(stage.folder, name, stage.work, "plain", flags) == 0
                && plain.matches(stage.work, "plain")
            if !restored, link != nil { throw SavedItem(path: stage.path + "/plain") }
            throw error
        }
    }

    private func writeAndInstall(_ plaintext: SecureBytes, in stage: Stage, checkAccess: () throws -> Void) throws {
        let fd = openat(stage.work, "plain", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, FileIO.fileMode)
        guard fd >= 0 else { throw FileIOError.posix(operation: "openat", path: path, errno: errno) }
        defer { close(fd) }
        let plain = try Identity(fd, path: path)
        do {
            try plaintext.withUnsafeBytes { try FileIO.writeAll(fd: fd, bytes: $0, path: path) }
            plaintext.wipe()
            guard fsync(fd) == 0 else { throw FileIOError.posix(operation: "fsync", path: path, errno: errno) }
            try install(plain, from: stage, checkAccess: checkAccess)
        } catch {
            ftruncate(fd, 0)
            if plain.matches(stage.work, "plain") { unlinkat(stage.work, "plain", 0) }
            throw error
        }
    }
}
