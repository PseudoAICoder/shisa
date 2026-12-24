import CryptoKit
import Foundation
import Testing
@testable import ShisaCore

@Suite struct RecoveryKeyTests {
    @Test func textRoundTrip() throws {
        for _ in 0..<20 {
            let key = try RecoveryKey.generate()
            let text = key.text
            #expect(text.hasPrefix("SHRK-2-"))
            #expect(text.count == 7 + 52)
            #expect(!text.contains("="))
            #expect(text.dropFirst(7).allSatisfy { $0.isUppercase || ("2"..."7").contains($0) })
            let parsed = try RecoveryKey.parse(text)
            #expect(parsed.text == text)
            #expect(parsed.publicKeys == key.publicKeys)
        }
    }

    @Test func sameSeedGivesSameKeys() throws {
        let seed = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
        let first = try RecoveryKey(seed: seed)
        let second = try RecoveryKey(seed: SymmetricKey(data: Data((0..<32).map { UInt8($0) })))
        #expect(first.publicKeys == second.publicKeys)
        #expect(first.mlkem.seedRepresentation == second.mlkem.seedRepresentation)
        #expect(first.x25519.rawRepresentation == second.x25519.rawRepresentation)
        #expect(first.text == second.text)
        #expect(try RecoveryKey.parse(first.text).publicKeys == first.publicKeys)
        #expect(try RecoveryKey.generate().publicKeys != first.publicKeys)
    }

    @Test func derivationFollowsTheSpec() throws {
        let seed = SymmetricKey(size: .bits256)
        let key = try RecoveryKey(seed: seed)
        let mlkemSeed = HKDF<SHA384>.deriveKey(inputKeyMaterial: seed, info: Data("shisa/v2/recovery/mlkem1024".utf8),
                                               outputByteCount: 64)
        let x25519 = HKDF<SHA384>.deriveKey(inputKeyMaterial: seed, info: Data("shisa/v2/recovery/x25519".utf8),
                                            outputByteCount: 32)
        #expect(mlkemSeed.withUnsafeBytes { Data($0) } == key.mlkem.seedRepresentation)
        #expect(x25519.withUnsafeBytes { Data($0) } == key.x25519.rawRepresentation)
        #expect(seed.withUnsafeBytes { "SHRK-2-" + Base32.encode(Data($0)) } == key.text)
    }

    @Test func parsesTolerantly() throws {
        let key = try RecoveryKey.generate()
        let body = String(key.text.dropFirst(7))
        var grouped = ""
        for (offset, character) in body.enumerated() {
            if offset > 0 && offset % 4 == 0 { grouped += offset % 8 == 0 ? " " : "-" }
            grouped.append(character)
        }
        let messy = "  shrk-2-" + grouped.lowercased() + "\n"
        #expect(try RecoveryKey.parse(messy).publicKeys == key.publicKeys)
    }

    @Test func rejectsBadInput() {
        #expect(throws: RecoveryKeyError.badPrefix) { try RecoveryKey.parse("SHRK-3-AAAA") }
        #expect(throws: RecoveryKeyError.badPrefix) { try RecoveryKey.parse("AAAA") }
        #expect(throws: RecoveryKeyError.badEncoding) { try RecoveryKey.parse("SHRK-2-AB1C") }
        #expect(throws: RecoveryKeyError.badLength) { try RecoveryKey.parse("SHRK-2-AAAAAAAA") }
        #expect(throws: (any Error).self) { try RecoveryKey.parse("SHRK-2-") }
    }

    @Test func oldFormatKeyIsRejectedAsOld() throws {
        let oldKey = "SHRK-1-" + Base32.encode(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        for text in [oldKey, oldKey.lowercased(), "  " + oldKey + "\n"] {
            #expect(throws: RecoveryKeyError.oldFormat) { try RecoveryKey.parse(text) }
        }
        let message = RecoveryKeyError.oldFormat.description
        #expect(message.contains("old format"))
        #expect(message.contains("SHRK-1-"))
    }

    @Test func base32MatchesRFC4648Vectors() {
        let vectors = ["": "", "f": "MY", "fo": "MZXQ", "foo": "MZXW6", "foob": "MZXW6YQ", "fooba": "MZXW6YTB", "foobar": "MZXW6YTBOI"]
        for (input, expected) in vectors {
            #expect(Base32.encode(Data(input.utf8)) == expected)
            #expect(Base32.decode(expected) == Data(input.utf8))
        }
    }
}
