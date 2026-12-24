import CryptoKit
import Foundation

public enum RecoveryKeyError: Error, Equatable, Sendable, CustomStringConvertible {
    case badPrefix
    case oldFormat
    case badEncoding
    case badLength

    public var description: String {
        switch self {
        case .badPrefix: "that is not a valid recovery key; it starts with \(RecoveryKey.prefix)"
        case .oldFormat:
            "that recovery key is from the old format (\(RecoveryKey.oldPrefix)), which this version of shisa does not read; "
                + "recover with the shisa build that created the vault"
        case .badEncoding: "that is not a valid recovery key; it uses only the letters A-Z and the digits 2-7"
        case .badLength: "that is not a valid recovery key; it is too short or too long"
        }
    }
}

/// The recovery key (spec 4.5): a random 32-byte seed, written as `SHRK-2-` followed by RFC 4648 base32 (uppercase, no
/// padding) of the seed. HKDF-SHA384 derives from the seed an ML-KEM-1024 key and an X25519 key.
public struct RecoveryKey: Sendable {
    public static let prefix = "SHRK-2-"
    public static let oldPrefix = "SHRK-1-"
    static let seedByteCount = 32
    static let mlkemInfo = Data("shisa/v2/recovery/mlkem1024".utf8)
    static let x25519Info = Data("shisa/v2/recovery/x25519".utf8)

    private let seed: SymmetricKey
    public let mlkem: MLKEM1024.PrivateKey
    public let x25519: Curve25519.KeyAgreement.PrivateKey

    public init(seed: SymmetricKey) throws {
        guard seed.bitCount == Self.seedByteCount * 8 else { throw RecoveryKeyError.badLength }
        let mlkemSeed = HKDF<SHA384>.deriveKey(inputKeyMaterial: seed, info: Self.mlkemInfo, outputByteCount: 64)
        let x25519Raw = HKDF<SHA384>.deriveKey(inputKeyMaterial: seed, info: Self.x25519Info, outputByteCount: 32)
        self.seed = seed
        mlkem = try mlkemSeed.withUnsafeBytes { try MLKEM1024.PrivateKey(seedRepresentation: $0, publicKey: nil) }
        x25519 = try x25519Raw.withUnsafeBytes { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
    }

    public static func generate() throws -> RecoveryKey {
        try RecoveryKey(seed: SymmetricKey(size: .bits256))
    }

    public var publicKeys: RecoveryPublicKeys {
        RecoveryPublicKeys(mlkem: mlkem.publicKey, x25519: x25519.publicKey)
    }

    public var text: String {
        seed.withUnsafeBytes { Self.prefix + Base32.encode(Data($0)) }
    }

    /// Parses a recovery key, ignoring case, spaces and hyphens after the prefix.
    public static func parse(_ text: String) throws -> RecoveryKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if upper.hasPrefix(oldPrefix) { throw RecoveryKeyError.oldFormat }
        guard upper.hasPrefix(prefix) else { throw RecoveryKeyError.badPrefix }
        let body = trimmed.dropFirst(prefix.count).filter { $0 != " " && $0 != "-" && !$0.isNewline && $0 != "\t" }
        guard var raw = Base32.decode(String(body)) else { throw RecoveryKeyError.badEncoding }
        defer { raw.zeroAndClear() }
        guard raw.count == seedByteCount else { throw RecoveryKeyError.badLength }
        do {
            return try RecoveryKey(seed: SymmetricKey(data: raw))
        } catch {
            throw RecoveryKeyError.badLength
        }
    }
}

enum Base32 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    static func encode(_ data: Data) -> String {
        var output = [UInt8]()
        output.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                output.append(alphabet[Int((buffer >> UInt32(bits - 5)) & 31)])
                bits -= 5
            }
        }
        if bits > 0 {
            output.append(alphabet[Int((buffer << UInt32(5 - bits)) & 31)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func decode(_ text: String) -> Data? {
        var output = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for scalar in text.uppercased().utf8 {
            let value: UInt8
            switch scalar {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): value = scalar - UInt8(ascii: "A")
            case UInt8(ascii: "2")...UInt8(ascii: "7"): value = scalar - UInt8(ascii: "2") + 26
            default: return nil
            }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                output.append(UInt8((buffer >> UInt32(bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        guard bits < 5, buffer & ((1 << UInt32(bits)) - 1) == 0 else { return nil }
        return output
    }
}
