import CryptoKit
import Foundation

/// The container and volume identifier of a vault volume. FSKit refuses a second container with an identifier that is
/// already loaded, so each vault folder (one per user and per build flavor) gets its own: a name-based UUID (RFC 9562
/// version 5) of the folder path. It is the same at every mount of that folder.
public enum VolumeIdentity {
    public static let namespace = UUID(uuidString: "5C1A0B7E-93D4-4E2A-8F61-7A3B2C9D0E14")!

    public static func uuid(forResource url: URL) -> UUID {
        uuid(forPath: url.standardizedFileURL.path(percentEncoded: false))
    }

    public static func uuid(forPath path: String) -> UUID {
        nameBased(path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path, namespace: namespace)
    }

    public static func nameBased(_ name: String, namespace: UUID) -> UUID {
        var bytes = withUnsafeBytes(of: namespace.uuid) { Array($0) }
        bytes.append(contentsOf: Array(name.utf8))
        var digest = Array(Insecure.SHA1.hash(data: bytes).prefix(16))
        digest[6] = (digest[6] & 0x0F) | 0x50
        digest[8] = (digest[8] & 0x3F) | 0x80
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }
}
