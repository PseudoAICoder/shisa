import CryptoKit
import Foundation

/// The public half of a hybrid manifest key: ML-DSA-87 (raw) and ECDSA P-256 (X9.63).
public struct ManifestPublicKeys: Sendable, Equatable, Codable {
    public let mldsa: Data
    public let ecdsa: Data

    public init(mldsa: Data, ecdsa: Data) throws(ManifestError) {
        do {
            _ = try MLDSA87.PublicKey(rawRepresentation: mldsa)
        } catch {
            throw ManifestError.keys("ML-DSA-87 public key malformed")
        }
        do {
            _ = try P256.Signing.PublicKey(x963Representation: ecdsa)
        } catch {
            throw ManifestError.keys("P-256 public key malformed")
        }
        self.mldsa = mldsa
        self.ecdsa = ecdsa
    }

    public init(json: JSONValue) throws(ManifestError) {
        guard let object = json.object,
              let mldsa = object["mldsa"]?.string.flatMap({ Data(base64Encoded: $0) }),
              let ecdsa = object["ecdsa"]?.string.flatMap({ Data(base64Encoded: $0) })
        else { throw ManifestError.keys("public key object malformed") }
        try self.init(mldsa: mldsa, ecdsa: ecdsa)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let mldsa = Data(base64Encoded: try container.decode(String.self, forKey: .mldsa)),
              let ecdsa = Data(base64Encoded: try container.decode(String.self, forKey: .ecdsa))
        else { throw ManifestError.keys("public key is not base64") }
        try self.init(mldsa: mldsa, ecdsa: ecdsa)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mldsa.base64EncodedString(), forKey: .mldsa)
        try container.encode(ecdsa.base64EncodedString(), forKey: .ecdsa)
    }

    public var json: JSONValue {
        .object(["mldsa": .string(mldsa.base64EncodedString()), "ecdsa": .string(ecdsa.base64EncodedString())])
    }

    /// Short id for logs: the first 12 hex digits of SHA-256 over both keys.
    public var fingerprint: String { String(sha256Hex(mldsa + ecdsa).prefix(12)) }

    public func verify(_ signature: HybridSignature, message: Data, context: Data) throws(ManifestError) {
        guard let mldsaKey = try? MLDSA87.PublicKey(rawRepresentation: mldsa),
              mldsaKey.isValidSignature(signature.mldsa, for: message, context: context)
        else { throw ManifestError.mldsaInvalid }
        guard let ecdsaKey = try? P256.Signing.PublicKey(x963Representation: ecdsa),
              let ecdsaSignature = try? P256.Signing.ECDSASignature(rawRepresentation: signature.ecdsa),
              ecdsaKey.isValidSignature(ecdsaSignature, for: message)
        else { throw ManifestError.ecdsaInvalid }
    }

    private enum CodingKeys: String, CodingKey { case mldsa, ecdsa }
}

/// Both signatures of a manifest or of `next_keys`: ML-DSA-87 with a context string, and 64-byte raw ECDSA P-256 with
/// SHA-256.
public struct HybridSignature: Sendable, Equatable {
    public let mldsa: Data
    public let ecdsa: Data

    public init(mldsa: Data, ecdsa: Data) {
        self.mldsa = mldsa
        self.ecdsa = ecdsa
    }

    init(json: JSONValue?) throws(ManifestError) {
        guard let object = json?.object else { throw ManifestError.signatureBlockMissing }
        guard let mldsaText = object["mldsa"]?.string else { throw ManifestError.mldsaMissing }
        guard let ecdsaText = object["ecdsa"]?.string else { throw ManifestError.ecdsaMissing }
        guard let mldsa = Data(base64Encoded: mldsaText) else { throw ManifestError.mldsaInvalid }
        guard let ecdsa = Data(base64Encoded: ecdsaText) else { throw ManifestError.ecdsaInvalid }
        self.init(mldsa: mldsa, ecdsa: ecdsa)
    }

    public var json: JSONValue {
        .object(["mldsa": .string(mldsa.base64EncodedString()), "ecdsa": .string(ecdsa.base64EncodedString())])
    }
}

/// A private hybrid key that signs manifests or `next_keys`. The release tool has a Secure Enclave version.
public protocol HybridSigner {
    var publicKeys: ManifestPublicKeys { get }
    func sign(_ message: Data, context: Data) throws -> HybridSignature
}

/// A hybrid key in memory: for the offline manifest recovery key and for tests.
public struct SoftwareHybridKey: HybridSigner {
    public let mldsa: MLDSA87.PrivateKey
    public let ecdsa: P256.Signing.PrivateKey
    public let publicKeys: ManifestPublicKeys

    public init() throws {
        try self.init(mldsa: try MLDSA87.PrivateKey(), ecdsa: P256.Signing.PrivateKey())
    }

    public init(mldsaSeed: Data, ecdsaRaw: Data) throws {
        try self.init(
            mldsa: try MLDSA87.PrivateKey(seedRepresentation: mldsaSeed, publicKey: nil),
            ecdsa: try P256.Signing.PrivateKey(rawRepresentation: ecdsaRaw))
    }

    private init(mldsa: MLDSA87.PrivateKey, ecdsa: P256.Signing.PrivateKey) throws {
        self.mldsa = mldsa
        self.ecdsa = ecdsa
        publicKeys = try ManifestPublicKeys(mldsa: mldsa.publicKey.rawRepresentation, ecdsa: ecdsa.publicKey.x963Representation)
    }

    public func sign(_ message: Data, context: Data) throws -> HybridSignature {
        HybridSignature(
            mldsa: try mldsa.signature(for: message, context: context),
            ecdsa: try ecdsa.signature(for: message).rawRepresentation)
    }

    /// The private key file format: `{"t":"shisa/v1/private-key","mldsa_seed":…,"ecdsa_raw":…}`.
    public var privateFile: Data {
        CanonicalJSON.encode(.object([
            "t": .string(Self.fileType),
            "mldsa_seed": .string(mldsa.seedRepresentation.base64EncodedString()),
            "ecdsa_raw": .string(ecdsa.rawRepresentation.base64EncodedString()),
        ]))
    }

    public init(privateFile data: Data) throws {
        guard let object = try CanonicalJSON.parse(data).object, object["t"]?.string == Self.fileType,
              let seed = object["mldsa_seed"]?.string.flatMap({ Data(base64Encoded: $0) }),
              let raw = object["ecdsa_raw"]?.string.flatMap({ Data(base64Encoded: $0) })
        else { throw ManifestError.keys("private key file malformed") }
        try self.init(mldsaSeed: seed, ecdsaRaw: raw)
    }

    static let fileType = "shisa/v1/private-key"
}

/// The manifest keys built into the app (`Contents/Resources/manifest-keys.json`): the manifest key and the
/// manifest recovery key, whose only use is to sign `next_keys`. `placeholder` marks a file whose private keys do
/// not exist; the app keeps update checks off with it.
public struct BuiltInKeys: Sendable, Equatable, Codable {
    public let manifest: ManifestPublicKeys
    public let recovery: ManifestPublicKeys
    public let placeholder: Bool?

    public init(manifest: ManifestPublicKeys, recovery: ManifestPublicKeys, placeholder: Bool? = nil) {
        self.manifest = manifest
        self.recovery = recovery
        self.placeholder = placeholder
    }

    public static let resourceName = "manifest-keys"

    public static func load(_ url: URL) throws(ManifestError) -> BuiltInKeys {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ManifestError.keys("cannot read \(url.path)")
        }
        do {
            return try JSONDecoder().decode(BuiltInKeys.self, from: data)
        } catch {
            throw ManifestError.keys("\(url.path) is malformed")
        }
    }

    public var isPlaceholder: Bool { placeholder == true }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }
}

public func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

public func sha256Hex(fileAt url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}
