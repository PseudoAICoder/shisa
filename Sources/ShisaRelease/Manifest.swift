import Foundation

/// A release manifest (install spec 12.2). `fields` keeps every member, so that a field this build does not
/// know is still part of the signed message and of the hash.
public struct ReleaseManifest: Sendable, Equatable {
    private static let legacyType = "shisa/v1/release-manifest"
    public static let type = "shisa/v2/release-manifest"
    public static let context = Data(type.utf8)

    public let fields: [String: JSONValue]
    public let version: String
    public let build: Int
    public let epoch: Int
    public let minEpoch: Int
    public let pkgSHA256: String
    public let pkgSize: Int
    public let edSignature: String
    public let released: String
    public let parents: [String]
    public let nextKeys: NextKeys?
    public let channel: ReleaseChannel?
    public let feedID: String?
    public var isLegacy: Bool { signatureContext != Self.context }
    private let signatureContext: Data

    public init(data: Data) throws(ManifestError) {
        guard let object = try CanonicalJSON.parse(data).object else { throw ManifestError.notObject }
        try self.init(fields: object)
    }

    public init(fields: [String: JSONValue]) throws(ManifestError) {
        guard let type = fields["t"]?.string else { throw ManifestError.field("t") }
        guard type == Self.type || type == Self.legacyType else { throw ManifestError.wrongType(type) }
        signatureContext = Data(type.utf8)
        func string(_ key: String) throws(ManifestError) -> String {
            guard let value = fields[key]?.string, !value.isEmpty else { throw ManifestError.field(key) }
            return value
        }
        func integer(_ key: String) throws(ManifestError) -> Int {
            guard let value = fields[key]?.integer, value >= 0 else { throw ManifestError.field(key) }
            return value
        }
        self.fields = fields
        version = try string("version")
        build = try integer("build")
        epoch = try integer("epoch")
        minEpoch = try integer("min_epoch")
        guard minEpoch <= epoch else { throw ManifestError.field("min_epoch") }
        pkgSHA256 = try string("pkg_sha256")
        guard isSHA256Hex(pkgSHA256) else { throw ManifestError.field("pkg_sha256") }
        pkgSize = try integer("pkg_size")
        edSignature = try string("ed_signature")
        released = try string("released")
        if type == Self.legacyType {
            guard fields["parents"] == nil else { throw ManifestError.field("parents") }
            switch fields["prev"] {
            case .null: parents = []
            case .string(let hash) where isSHA256Hex(hash): parents = [hash]
            default: throw ManifestError.field("prev")
            }
        } else {
            guard fields["prev"] == nil else { throw ManifestError.field("prev") }
            guard let values = fields["parents"]?.array else { throw ManifestError.field("parents") }
            let hashes = values.compactMap(\.string)
            guard hashes.count == values.count, hashes.allSatisfy(isSHA256Hex), Set(hashes).count == hashes.count else {
                throw ManifestError.field("parents")
            }
            parents = hashes
        }
        if type == Self.type, fields["channel"] != nil || fields["feed_id"] != nil {
            guard let value = try ReleaseChannel(rawValue: string("channel")) else { throw ManifestError.field("channel") }
            channel = value
            feedID = try ReleaseFeed(channel: value, identity: string("feed_id"), allowHTTP: true).identity
        } else {
            channel = nil
            feedID = nil
        }
        switch fields["next_keys"] {
        case .null: nextKeys = nil
        case .some(let value) where parents.count < 2: nextKeys = try NextKeys(json: value)
        case .some: throw ManifestError.field("next_keys")
        case nil: throw ManifestError.field("next_keys")
        }
    }

    /// The fields that a release signs. An empty `parents` array starts a chain.
    public struct Unsigned: Sendable {
        public var version: String
        public var build: Int
        public var epoch: Int
        public var minEpoch: Int
        public var pkgSHA256: String
        public var pkgSize: Int
        public var edSignature: String
        public var released: String
        public var parents: [String]
        public var nextKeys: NextKeys?
        public var channel: ReleaseChannel?
        public var feedID: String?

        public init(
            version: String, build: Int, epoch: Int, minEpoch: Int, pkgSHA256: String, pkgSize: Int,
            edSignature: String, released: String, parents: [String], nextKeys: NextKeys? = nil,
            channel: ReleaseChannel? = nil, feedID: String? = nil
        ) {
            self.version = version
            self.build = build
            self.epoch = epoch
            self.minEpoch = minEpoch
            self.pkgSHA256 = pkgSHA256
            self.pkgSize = pkgSize
            self.edSignature = edSignature
            self.released = released
            self.parents = parents
            self.nextKeys = nextKeys
            self.channel = channel
            self.feedID = feedID
        }

        public var fields: [String: JSONValue] {
            var fields: [String: JSONValue] = [
                "t": .string(ReleaseManifest.type),
                "version": .string(version),
                "build": .integer(build),
                "epoch": .integer(epoch),
                "min_epoch": .integer(minEpoch),
                "pkg_sha256": .string(pkgSHA256),
                "pkg_size": .integer(pkgSize),
                "ed_signature": .string(edSignature),
                "released": .string(released),
                "parents": .array(parents.map(JSONValue.string)),
                "next_keys": nextKeys?.json ?? .null,
            ]
            fields["channel"] = channel.map { .string($0.rawValue) }
            fields["feed_id"] = feedID.map(JSONValue.string)
            return fields
        }

        public func signed(by signer: HybridSigner) throws -> ReleaseManifest {
            let manifest = try ReleaseManifest(fields: fields)
            var all = manifest.fields
            all["sig"] = try signer.sign(manifest.signedMessage, context: ReleaseManifest.context).json
            return try ReleaseManifest(fields: all)
        }
    }

    /// The canonical JSON without `sig`: the message that both signatures cover.
    public var signedMessage: Data {
        var unsigned = fields
        unsigned.removeValue(forKey: "sig")
        return CanonicalJSON.encode(.object(unsigned))
    }

    /// The canonical JSON with `sig`: the file on the host and the input of `hash`.
    public var canonical: Data { CanonicalJSON.encode(.object(fields)) }

    /// SHA-256 of the canonical JSON with `sig`, the value that a child manifest lists in `parents`.
    public var hash: String { sha256Hex(canonical) }

    public func verifySignatures(_ keys: ManifestPublicKeys) throws(ManifestError) {
        let signature = try HybridSignature(json: fields["sig"])
        try keys.verify(signature, message: signedMessage, context: signatureContext)
    }

    /// The key that must have signed this manifest, given the key in effect before it: `next_keys` takes effect from
    /// the manifest that carries it. `next_keys` must be signed by the key before it or by the recovery key.
    public func signingKeys(after previous: ManifestPublicKeys, recovery: ManifestPublicKeys) throws(ManifestError) -> ManifestPublicKeys {
        guard let nextKeys else { return previous }
        try nextKeys.verify(current: previous, recovery: recovery)
        return nextKeys.keys
    }

    /// The check of a manifest for the build that carries `own` keys (D7 and `postinstall`): signed by `own`, and a
    /// `next_keys` in it, if any, announces `own`.
    public func verifyAnchored(own: ManifestPublicKeys) throws(ManifestError) {
        if let nextKeys, nextKeys.keys != own {
            throw ManifestError.nextKeys("announces key \(nextKeys.keys.fingerprint), this build has \(own.fingerprint)")
        }
        try verifySignatures(own)
    }
}

/// `next_keys`: a new manifest key, signed by the key before it (`signer` "current") or by the manifest recovery
/// key (`signer` "recovery"), with ML-DSA context `shisa/v1/next-keys`.
public struct NextKeys: Sendable, Equatable {
    public static let type = "shisa/v1/next-keys"
    public static let context = Data(type.utf8)

    public enum Signer: String, Sendable {
        case current
        case recovery
    }

    public let keys: ManifestPublicKeys
    public let signer: Signer
    let fields: [String: JSONValue]

    public init(json: JSONValue) throws(ManifestError) {
        guard let object = json.object else { throw ManifestError.nextKeys("not an object") }
        guard object["t"]?.string == Self.type else { throw ManifestError.nextKeys("type is not \(Self.type)") }
        guard let signer = object["signer"]?.string.flatMap(Signer.init(rawValue:)) else {
            throw ManifestError.nextKeys("signer is not current or recovery")
        }
        guard let keys = object["keys"] else { throw ManifestError.nextKeys("keys missing") }
        self.keys = try ManifestPublicKeys(json: keys)
        self.signer = signer
        fields = object
    }

    public static func sign(keys: ManifestPublicKeys, as signer: Signer, with key: HybridSigner) throws -> NextKeys {
        let unsigned: [String: JSONValue] = ["t": .string(type), "keys": keys.json, "signer": .string(signer.rawValue)]
        var all = unsigned
        all["sig"] = try key.sign(CanonicalJSON.encode(.object(unsigned)), context: context).json
        return try NextKeys(json: .object(all))
    }

    public var json: JSONValue { .object(fields) }

    public func verify(current: ManifestPublicKeys, recovery: ManifestPublicKeys) throws(ManifestError) {
        var unsigned = fields
        unsigned.removeValue(forKey: "sig")
        do {
            let signature = try HybridSignature(json: fields["sig"])
            try (signer == .current ? current : recovery)
                .verify(signature, message: CanonicalJSON.encode(.object(unsigned)), context: Self.context)
        } catch {
            throw ManifestError.nextKeys("\(signer.rawValue) key: \(error.description)")
        }
    }
}

func isSHA256Hex(_ text: String) -> Bool {
    text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
}
