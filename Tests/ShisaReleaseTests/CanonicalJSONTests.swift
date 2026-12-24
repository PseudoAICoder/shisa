import Foundation
import Testing
@testable import ShisaRelease

@Suite struct CanonicalJSONTests {
    func canonical(_ text: String) throws -> String {
        CanonicalJSON.text(try CanonicalJSON.parse(Data(text.utf8)))
    }

    @Test func sortsKeysAndRemovesWhiteSpace() throws {
        #expect(try canonical(#"{ "b" : 1, "a" : { "d" : null, "c" : "x" } }"#) == #"{"a":{"c":"x","d":null},"b":1}"#)
    }

    @Test func sortsKeysByUTF16CodeUnits() throws {
        let text = CanonicalJSON.text(.object(["\u{E000}": .integer(1), "\u{1F600}": .integer(2), "a": .integer(3)]))
        #expect(text == "{\"a\":3,\"\u{1F600}\":2,\"\u{E000}\":1}")
    }

    @Test func escapesStringsAsRFC8785() {
        let text = CanonicalJSON.text(.string("q\"b\\s/\u{08}\u{0C}\n\r\t\u{01}\u{1F}é\u{2028}"))
        #expect(text == #""q\"b\\s/\b\f\n\r\t\u0001\u001fé"# + "\u{2028}\"")
    }

    @Test func writesIntegersWithoutExponent() {
        #expect(CanonicalJSON.text(.object(["n": .integer(18_342_011), "z": .integer(0), "m": .integer(-5)]))
            == #"{"m":-5,"n":18342011,"z":0}"#)
    }

    @Test func keepsArrayOrderAndCanonicalizesEntries() throws {
        #expect(try canonical(#"{ "parents" : [ "b", "a", {"z": 1, "x": null} ] }"#)
            == #"{"parents":["b","a",{"x":null,"z":1}]}"#)
    }

    @Test(arguments: [#"{"a":1.5}"#, #"{"a":1.0}"#, #"{"a":true}"#, #"{"a":[true]}"#, #"{"a":1e400}"#, #"{"a":123456789012345678901234567890}"#])
    func refusesValuesOutsideTheSubset(_ text: String) {
        #expect(throws: ManifestError.self) { try CanonicalJSON.parse(Data(text.utf8)) }
    }

    @Test func refusesText() {
        #expect(throws: ManifestError.notJSON) { try CanonicalJSON.parse(Data("not json".utf8)) }
    }
}

@Suite struct VectorTests {
    static func vector(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Vectors/\(name)", withExtension: nil))
        return try Data(contentsOf: url)
    }

    @Test func vectorsVerifyAndHash() throws {
        let keys = try JSONDecoder().decode(BuiltInKeys.self, from: try Self.vector("manifest-keys.json"))
        let hashes = String(decoding: try Self.vector("hashes.txt"), as: UTF8.self).split(separator: "\n").map(String.init)
        let first = try ReleaseManifest(data: try Self.vector("manifest-1.json"))
        let second = try ReleaseManifest(data: try Self.vector("manifest-2.json"))
        try first.verifySignatures(keys.manifest)
        try second.verifySignatures(keys.manifest)
        #expect(first.hash == hashes[0])
        #expect(second.hash == hashes[1])
        #expect(first.parents.isEmpty)
        #expect(second.parents == [hashes[0]])
        #expect(first.canonical == (try Self.vector("manifest-1.json")))
        #expect(first.pkgSHA256 == sha256Hex(try Self.vector("pkg-1.bin")))
        #expect(second.pkgSize == (try Self.vector("pkg-2.bin")).count)
    }

    @Test func vectorSignedMessageIsCanonicalWithoutSig() throws {
        let manifest = try ReleaseManifest(data: try Self.vector("manifest-1.json"))
        let message = String(decoding: manifest.signedMessage, as: UTF8.self)
        #expect(message.hasPrefix(#"{"build":1,"ed_signature":"ZWQx","epoch":1,"min_epoch":1,"next_keys":null,"pkg_sha256":"#))
        #expect(message.hasSuffix(#""prev":null,"released":"2026-12-11T00:00:00Z","t":"shisa/v1/release-manifest","version":"0.1.0"}"#))
        #expect(!message.contains("\"sig\""))
    }

    @Test func vectorWithChangedFieldFails() throws {
        let keys = try JSONDecoder().decode(BuiltInKeys.self, from: try Self.vector("manifest-keys.json"))
        let manifest = try ReleaseManifest(data: try Self.vector("manifest-2.json"))
        let changed = try manifest.replacing { $0["pkg_size"] = .integer(18) }
        #expect(throws: ManifestError.mldsaInvalid) { try changed.verifySignatures(keys.manifest) }
        let added = try manifest.replacing { $0["extra"] = .string("x") }
        #expect(throws: ManifestError.mldsaInvalid) { try added.verifySignatures(keys.manifest) }
    }

    @Test func legacyManifestRefusesParentsField() throws {
        let manifest = try ReleaseManifest(data: try Self.vector("manifest-2.json"))
        #expect(throws: ManifestError.field("parents")) {
            try manifest.replacing { $0["parents"] = .array([]) }
        }
    }

    @Test func parsedWhiteSpaceAndOrderDoNotChangeTheHash() throws {
        let manifest = try ReleaseManifest(data: try Self.vector("manifest-1.json"))
        let pretty = try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: manifest.canonical), options: [.prettyPrinted])
        #expect(try ReleaseManifest(data: pretty).hash == manifest.hash)
    }
}

@Suite struct ManifestFieldTests {
    @Test func refusesWrongTypeAndMissingFields() throws {
        let fixture = try Fixture()
        let manifest = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        #expect(throws: ManifestError.wrongType("other")) { try manifest.replacing { $0["t"] = .string("other") } }
        for key in ["version", "build", "epoch", "min_epoch", "pkg_sha256", "pkg_size", "ed_signature", "released", "parents", "next_keys"] {
            #expect(throws: ManifestError.field(key)) { try manifest.replacing { $0.removeValue(forKey: key) } }
        }
        #expect(throws: ManifestError.field("build")) { try manifest.replacing { $0["build"] = .string("1") } }
        #expect(throws: ManifestError.field("build")) { try manifest.replacing { $0["build"] = .integer(-1) } }
        #expect(throws: ManifestError.field("prev")) { try manifest.replacing { $0["prev"] = .null } }
        #expect(throws: ManifestError.field("pkg_sha256")) { try manifest.replacing { $0["pkg_sha256"] = .string(String(repeating: "A", count: 64)) } }
        #expect(throws: ManifestError.field("min_epoch")) { try manifest.replacing { $0["min_epoch"] = .integer(2) } }
    }

    @Test(arguments: [2, 3, 5])
    func signsAndPreservesTheOrderOfAllParents(_ parentCount: Int) throws {
        let fixture = try Fixture()
        let parents = (0..<parentCount).map { String(repeating: String($0), count: 64) }
        var unsigned = fixture.unsigned(build: 10, prev: nil)
        unsigned.parents = parents
        let manifest = try fixture.signed(unsigned)
        let parsed = try ReleaseManifest(data: manifest.canonical)
        #expect(parsed.fields["t"]?.string == "shisa/v2/release-manifest")
        #expect(parsed.parents == parents)
        try parsed.verifySignatures(fixture.key.publicKeys)
        let reordered = try parsed.replacing { $0["parents"] = .array(parents.reversed().map(JSONValue.string)) }
        #expect(throws: ManifestError.mldsaInvalid) { try reordered.verifySignatures(fixture.key.publicKeys) }
    }

    @Test func refusesInvalidParentsAndMergeKeyRotation() throws {
        let fixture = try Fixture()
        let release = String(repeating: "a", count: 64)
        let staging = String(repeating: "b", count: 64)
        let extra = String(repeating: "c", count: 64)
        var unsigned = fixture.unsigned(build: 3, prev: nil)
        let root = try fixture.signed(unsigned)
        #expect(root.parents.isEmpty)
        #expect(throws: ManifestError.field("parents")) {
            try root.replacing { $0["parents"] = .array([.null]) }
        }
        for parents in [["abc"], [release, release], [release, staging, "abc"], [release, staging, release]] {
            unsigned.parents = parents
            #expect(throws: ManifestError.field("parents")) { try fixture.signed(unsigned) }
        }
        unsigned.nextKeys = try NextKeys.sign(keys: fixture.key.publicKeys, as: .current, with: fixture.key)
        for parents in [[release, staging], [release, staging, extra]] {
            unsigned.parents = parents
            #expect(throws: ManifestError.field("next_keys")) { try fixture.signed(unsigned) }
        }
    }

    @Test func refusesASignatureByAnotherKey() throws {
        let fixture = try Fixture()
        let other = try SoftwareHybridKey()
        let manifest = try fixture.signed(fixture.unsigned(build: 1, prev: nil), by: other)
        #expect(throws: ManifestError.mldsaInvalid) { try manifest.verifySignatures(fixture.key.publicKeys) }
    }

    @Test func mldsaUsesTheManifestContext() throws {
        let fixture = try Fixture()
        let manifest = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        let signature = try #require(Data(base64Encoded: manifest.fields["sig"]?.object?["mldsa"]?.string ?? ""))
        #expect(throws: ManifestError.mldsaInvalid) {
            try fixture.key.publicKeys.verify(
                HybridSignature(mldsa: signature, ecdsa: Data()), message: manifest.signedMessage, context: Data("shisa/v1/release-manifest".utf8))
        }
        let ecdsa = try #require(Data(base64Encoded: manifest.fields["sig"]?.object?["ecdsa"]?.string ?? ""))
        #expect(ecdsa.count == 64)
    }

    @Test func privateKeyFileRoundTrips() throws {
        let key = try SoftwareHybridKey()
        let loaded = try SoftwareHybridKey(privateFile: key.privateFile)
        #expect(loaded.publicKeys == key.publicKeys)
    }
}
