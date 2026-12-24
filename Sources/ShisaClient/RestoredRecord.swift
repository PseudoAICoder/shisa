import CryptoKit
import Darwin
import Foundation
import ShisaCore

struct RestoredRecord: Codable, Equatable {
    static let sizeLimit = 4096
    static let chunkSize = 1 << 20

    var storeSHA256: String

    static func file(_ paths: VaultPaths) -> URL { paths.supportDirectory.appending(path: "restored.json") }

    static func provesThatNothingIsProtected(_ paths: VaultPaths) -> Bool {
        guard hasVault(paths) else { return true }
        guard let data = try? FileIO.readFile(file(paths), limit: sizeLimit),
              let record = try? JSONDecoder().decode(RestoredRecord.self, from: data)
        else { return false }
        return record == RestoredRecord(store: paths.databaseFile)
    }

    static func hasVault(_ paths: VaultPaths) -> Bool {
        var info = stat()
        return lstat(paths.databaseFile.path(percentEncoded: false), &info) == 0 || errno != ENOENT
    }

    init(storeSHA256: String) {
        self.storeSHA256 = storeSHA256
    }

    init?(store: URL) {
        guard Self.writeAheadLogIsEmpty(store), let digest = Self.digest(store), Self.writeAheadLogIsEmpty(store) else { return nil }
        storeSHA256 = digest
    }

    func write(_ paths: VaultPaths) throws {
        try FileIO.atomicWrite(JSONEncoder().encode(self), to: Self.file(paths))
    }

    private static func writeAheadLogIsEmpty(_ store: URL) -> Bool {
        var info = stat()
        guard lstat(store.path(percentEncoded: false) + "-wal", &info) == 0 else { return errno == ENOENT }
        return info.st_size == 0
    }

    private static func digest(_ store: URL) -> String? {
        let descriptor = open(store.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var hash = SHA256()
        do {
            while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty { hash.update(data: chunk) }
        } catch {
            return nil
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
