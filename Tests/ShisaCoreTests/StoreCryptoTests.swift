import CryptoKit
import Foundation
import Testing
@testable import ShisaCore

@Suite struct StoreCryptoTests {
    let keys: TestKeys
    let id = "9f2c41d07ab3e655"

    init() throws {
        keys = try TestKeys()
    }

    @Test(arguments: [0, 1, 116, 3389, 1 << 20])
    func roundTripThroughBothRecipients(size: Int) throws {
        let plaintext = randomContent(size)
        let document = try StoreCrypto.seal(plaintext, id: id, to: keys.publicKeys)
        let reparsed = try StoreDocument.decode(document.encoded())
        #expect(reparsed == document)

        let viaDevice = try StoreCrypto.decrypt(reparsed, expectedID: id, device: keys.device)
        #expect(try contents(of: viaDevice) == plaintext)

        let parsedRecovery = try RecoveryKey.parse(keys.recovery.text)
        let viaRecovery = try StoreCrypto.decrypt(reparsed, expectedID: id, recovery: parsedRecovery)
        #expect(try contents(of: viaRecovery) == plaintext)
    }

    @Test func documentHasSpecShape() throws {
        let document = try StoreCrypto.seal(fakeContent(10), id: id, to: keys.publicKeys)
        let object = try #require(JSONSerialization.jsonObject(with: document.encoded()) as? [String: Any])
        #expect(Set(object.keys) == ["v", "id", "recipients", "sealed"])
        #expect(object["v"] as? Int == 2)
        let recipients = try #require(object["recipients"] as? [[String: String]])
        #expect(recipients.map { $0["type"] } == ["device", "recovery-mlkem1024-x25519"])
        #expect(recipients[0]["algorithm"] == "ML-KEM-1024+P-256")
        #expect(recipients[0]["provider"] == "software")
        #expect(Set(recipients[0].keys) == ["type", "algorithm", "provider", "kem", "epk", "wrapped"])
        #expect(Set(recipients[1].keys) == ["type", "kem", "epk", "wrapped"])
        for recipient in recipients {
            #expect(Data(base64Encoded: recipient["kem"]!)?.count == 1568)
            #expect(Data(base64Encoded: recipient["wrapped"]!)?.count == 12 + 32 + 16)
        }
        #expect(Data(base64Encoded: recipients[0]["epk"]!)?.count == 65)
        #expect(Data(base64Encoded: recipients[1]["epk"]!)?.count == 32)
        #expect(document.plaintextSize == 10)
    }

    @Test func deviceMetadataIsBoundToTheWrap() throws {
        var document = try sealed()
        document.recipients[0].otherFields["provider"] = .string("secure-enclave")
        #expect(throws: StoreCryptoError.missingRecipient("device")) { try StoreCrypto.decrypt(document, expectedID: id, device: keys.device) }
        document.recipients[0].otherFields["algorithm"] = .string("unknown")
        #expect(throws: StoreCryptoError.missingRecipient("device")) { try StoreCrypto.decrypt(document, expectedID: id, device: keys.device) }
        #expect(try contents(of: StoreCrypto.decrypt(document, expectedID: id, recovery: keys.recovery)) == fakeContent(200))
    }

    @Test func fileKeyUnwrappedOnceOpensContent() throws {
        let plaintext = fakeContent(64)
        let document = try StoreCrypto.seal(plaintext, id: id, to: keys.publicKeys)
        let fileKey = try StoreCrypto.unwrapFileKey(document, expectedID: id, device: keys.device)
        #expect(try contents(of: StoreCrypto.open(document, expectedID: id, fileKey: fileKey)) == plaintext)
    }

    func sealed() throws -> StoreDocument {
        try StoreCrypto.seal(fakeContent(200), id: id, to: keys.publicKeys)
    }

    func expectBothFail(_ document: StoreDocument, expectedID: String? = nil) {
        let expected = expectedID ?? id
        #expect(throws: (any Error).self) { try StoreCrypto.decrypt(document, expectedID: expected, device: keys.device) }
        #expect(throws: (any Error).self) { try StoreCrypto.decrypt(document, expectedID: expected, recovery: keys.recovery) }
    }

    @Test func tamperedSealedFails() throws {
        var document = try sealed()
        document.sealed[20] ^= 0x01
        expectBothFail(document)
    }

    func expectEachRecipientFails(after tamper: (inout StoreRecipient) -> Void) throws {
        for index in 0..<2 {
            var document = try sealed()
            tamper(&document.recipients[index])
            if index == 0 {
                #expect(throws: StoreCryptoError.unwrapFailed) {
                    try StoreCrypto.decrypt(document, expectedID: id, device: keys.device)
                }
                #expect(throws: Never.self) { try StoreCrypto.decrypt(document, expectedID: id, recovery: keys.recovery) }
            } else {
                #expect(throws: StoreCryptoError.unwrapFailed) {
                    try StoreCrypto.decrypt(document, expectedID: id, recovery: keys.recovery)
                }
                #expect(throws: Never.self) { try StoreCrypto.decrypt(document, expectedID: id, device: keys.device) }
            }
        }
    }

    @Test func tamperedWrappedFails() throws {
        try expectEachRecipientFails { $0.wrapped![14] ^= 0x80 }
        try expectEachRecipientFails { $0.wrapped = $0.wrapped!.prefix(40) }
    }

    @Test func tamperedKemFails() throws {
        try expectEachRecipientFails { $0.kem![100] ^= 0x01 }
        try expectEachRecipientFails { $0.kem![1567] ^= 0x80 }
        try expectEachRecipientFails { $0.kem = $0.kem!.prefix(1567) }
        try expectEachRecipientFails { $0.kem = Data() }
    }

    @Test func kemFromAnotherWrapFails() throws {
        let other = try sealed()
        var document = try sealed()
        for index in 0..<2 { document.recipients[index].kem = other.recipients[index].kem }
        expectBothFail(document)
    }

    @Test func tamperedEpkFails() throws {
        var document = try sealed()
        document.recipients[0].epk = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        document.recipients[1].epk = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        expectBothFail(document)

        var garbage = try sealed()
        garbage.recipients[0].epk![5] ^= 0xFF
        garbage.recipients[1].epk![5] ^= 0xFF
        expectBothFail(garbage)

        try expectEachRecipientFails { $0.epk![20] ^= 0x01 }
    }

    @Test func wrongTypeStringFails() throws {
        var swapped = try sealed()
        swapped.recipients[0].type = RecipientType.recoveryMLKEMX25519
        swapped.recipients[1].type = RecipientType.device
        expectBothFail(swapped)

        var renamed = try sealed()
        renamed.recipients[0].type = "se-mlkem768-p256"
        renamed.recipients[1].type = "recovery-x25519"
        #expect(throws: StoreCryptoError.missingRecipient("device")) {
            try StoreCrypto.decrypt(renamed, expectedID: id, device: keys.device)
        }
        #expect(throws: StoreCryptoError.missingRecipient("recovery-mlkem1024-x25519")) {
            try StoreCrypto.decrypt(renamed, expectedID: id, recovery: keys.recovery)
        }
    }

    @Test func wrapsAreBoundToTheirTypeAndID() throws {
        let document = try sealed()
        let device = document.recipients[0]
        let candidate = StoreCrypto.WrappedCandidate(kem: device.kem!, epk: device.epk!, wrapped: device.wrapped!)
        let mlkemSecret = try keys.device.decapsulate(device.kem!)
        let ecdhSecret = try keys.device.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: device.epk!))
        let genuine = keys.device.publicKeys.hybridRecipient
        #expect(throws: Never.self) {
            try StoreCrypto.unwrap(candidate, output: SecureBytes(count: 32), material: SecureBytes(count: 64),
                                   mlkemSecret: mlkemSecret, ecdhSecret: ecdhSecret, recipient: genuine, id: id)
        }
        let otherType = HybridRecipient(type: "se-other", mlkemPublic: genuine.mlkemPublic, ecPublic: genuine.ecPublic)
        #expect(throws: StoreCryptoError.unwrapFailed) {
            try StoreCrypto.unwrap(candidate, output: SecureBytes(count: 32), material: SecureBytes(count: 64),
                                   mlkemSecret: mlkemSecret, ecdhSecret: ecdhSecret, recipient: otherType, id: id)
        }
        #expect(throws: StoreCryptoError.unwrapFailed) {
            try StoreCrypto.unwrap(candidate, output: SecureBytes(count: 32), material: SecureBytes(count: 64),
                                   mlkemSecret: mlkemSecret, ecdhSecret: ecdhSecret, recipient: genuine,
                                   id: "0000000000000000")
        }
    }

    @Test func wrongIDFails() throws {
        let document = try sealed()
        expectBothFail(document, expectedID: "0000000000000000")

        var relabelled = document
        relabelled.id = "0000000000000000"
        expectBothFail(relabelled, expectedID: "0000000000000000")
    }

    @Test func wrongVersionFails() throws {
        for version in [1, 3] {
            var document = try sealed()
            document.v = version
            #expect(throws: StoreCryptoError.unsupportedVersion(version)) {
                try StoreCrypto.decrypt(document, expectedID: id, device: keys.device)
            }
            #expect(throws: StoreCryptoError.unsupportedVersion(version)) {
                try StoreCrypto.decrypt(document, expectedID: id, recovery: keys.recovery)
            }
        }
    }

    @Test func v1DocumentIsRefusedWithAClearError() throws {
        let v1 = """
            {"v": 1, "id": "\(id)", "recipients": [
              {"type": "se-p256", "epk": "\(P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString())",
               "wrapped": "\(randomContent(60).base64EncodedString())"},
              {"type": "recovery-x25519", "epk": "\(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString())",
               "wrapped": "\(randomContent(60).base64EncodedString())"}],
             "sealed": "\(randomContent(228).base64EncodedString())"}
            """
        let document = try StoreDocument.decode(Data(v1.utf8))
        #expect(throws: StoreCryptoError.unsupportedVersion(1)) {
            try StoreCrypto.decrypt(document, expectedID: id, device: keys.device)
        }
        #expect(throws: StoreCryptoError.unsupportedVersion(1)) {
            try StoreCrypto.decrypt(document, expectedID: id, recovery: keys.recovery)
        }
        #expect(describeVaultError(StoreCryptoError.unsupportedVersion(1)).contains("older shisa"))
    }

    @Test func truncatedOrGarbageJSONFails() throws {
        let data = try sealed().encoded()
        for length in [0, 1, data.count / 2, data.count - 2] {
            #expect(throws: StoreCryptoError.malformedDocument) { try StoreDocument.decode(data.prefix(length)) }
        }
        #expect(throws: StoreCryptoError.malformedDocument) { try StoreDocument.decode(Data("not json".utf8)) }
        let badBase64 = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"sealed\" : \"", with: "\"sealed\" : \"!!")
        #expect(throws: StoreCryptoError.malformedDocument) { try StoreDocument.decode(Data(badBase64.utf8)) }
    }

    @Test func truncatedSealedBoxFails() throws {
        var document = try sealed()
        document.sealed = document.sealed.prefix(20)
        expectBothFail(document)
    }

    @Test func missingRecipientFails() throws {
        var document = try sealed()
        document.recipients.removeAll { $0.type == RecipientType.device }
        #expect(throws: StoreCryptoError.missingRecipient("device")) {
            try StoreCrypto.decrypt(document, expectedID: id, device: keys.device)
        }
        #expect(throws: Never.self) { try StoreCrypto.decrypt(document, expectedID: id, recovery: keys.recovery) }
    }

    @Test func wrongDeviceKeyFails() throws {
        let document = try sealed()
        #expect(throws: StoreCryptoError.unwrapFailed) {
            try StoreCrypto.decrypt(document, expectedID: id, device: SoftwareDeviceKey())
        }
    }

    @Test func wrongRecoveryKeyFails() throws {
        let document = try sealed()
        #expect(throws: StoreCryptoError.unwrapFailed) {
            try StoreCrypto.decrypt(document, expectedID: id, recovery: RecoveryKey.generate())
        }
    }

    @Test func breakingEitherHalfOfTheHybridFails() throws {
        let other = try TestKeys()
        let mixedDevice = DevicePublicKeys(mlkem: keys.device.publicKeys.mlkem, p256: other.device.publicKeys.p256)
        let mixedRecovery = RecoveryPublicKeys(mlkem: other.recovery.publicKeys.mlkem, x25519: keys.recovery.publicKeys.x25519)
        let document = try StoreCrypto.seal(fakeContent(20), id: id,
                                            to: RecipientPublicKeys(device: mixedDevice, recovery: mixedRecovery))
        expectBothFail(document)
    }

    @Test func unknownRecipientSkippedAndPreserved() throws {
        let plaintext = fakeContent(50)
        let document = try StoreCrypto.seal(plaintext, id: id, to: keys.publicKeys)
        var object = try #require(JSONSerialization.jsonObject(with: document.encoded()) as? [String: Any])
        var recipients = try #require(object["recipients"] as? [[String: Any]])
        let unknown: [String: Any] = ["type": "approver-p256", "device": "phone-1", "kem": "AAAA", "epk": "AAAA", "nested": ["a": 1]]
        recipients.insert(unknown, at: 0)
        object["recipients"] = recipients
        let data = try JSONSerialization.data(withJSONObject: object)

        let decoded = try StoreDocument.decode(data)
        #expect(decoded.recipients.count == 3)
        #expect(try contents(of: StoreCrypto.decrypt(decoded, expectedID: id, device: keys.device)) == plaintext)
        #expect(try contents(of: StoreCrypto.decrypt(decoded, expectedID: id, recovery: keys.recovery)) == plaintext)

        let reencoded = try #require(JSONSerialization.jsonObject(with: decoded.encoded()) as? [String: Any])
        let first = try #require((reencoded["recipients"] as? [[String: Any]])?.first)
        #expect(first["type"] as? String == "approver-p256")
        #expect(first["device"] as? String == "phone-1")
        #expect(first["kem"] as? String == "AAAA")
        #expect(first["epk"] as? String == "AAAA")
        #expect((first["nested"] as? [String: Int]) == ["a": 1])
        #expect(try StoreDocument.decode(decoded.encoded()) == decoded)
    }

    @Test func invalidIDRefusedWhenSealing() {
        #expect(throws: StoreCryptoError.invalidID) {
            try StoreCrypto.seal(fakeContent(1), id: "../../etc", to: keys.publicKeys)
        }
    }
}

extension StoreCryptoTests {
    @Test func unauthenticatedOutputIsWiped() throws {
        let key = SymmetricKey(size: .bits256)
        let marker = randomContent(4096)
        let output = try SecureBytes(count: marker.count)
        var sealed = try StoreCrypto.sealLocked(marker, using: key, authenticating: Data())
        sealed[sealed.endIndex - 1] ^= 1
        #expect(throws: StoreCryptoError.decryptionFailed) {
            try StoreCrypto.openLocked(sealed, using: key, authenticating: Data(), into: output)
        }
        #expect(output.wiped)
    }

    @Test func cancelledOpenWipesOutput() async throws {
        let output = try SecureBytes(count: 32)
        let key = SymmetricKey(size: .bits256)
        let sealed = try StoreCrypto.sealLocked(randomContent(32), using: key, authenticating: Data())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try StoreCrypto.openLocked(sealed, using: key, authenticating: Data(), into: output)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(output.wiped)
    }

    @Test func exhaustedOutputDoesNotRequestKey() throws {
        var document = try sealed()
        document.sealed = Data(count: (64 << 20) + 29)
        #expect(throws: SecureBytesError.allocationFailed) {
            try StoreCrypto.decrypt(document, expectedID: id) {
                Issue.record("The operation requested a key before it reserved space for the content.")
                throw StoreCryptoError.unwrapFailed
            }
        }
    }

    @Test func concurrentDecryptionAndExpiry() async throws {
        let marker = randomContent(2048)
        let document = try StoreCrypto.seal(marker, id: id, to: keys.publicKeys)
        #expect(try document.encoded().range(of: marker) == nil)
        let fileKey = try StoreCrypto.unwrapFileKey(document, expectedID: id, device: keys.device)
        defer { fileKey.wipe() }
        let clock = FakeClock()
        let grants = GrantTable(clock: clock)
        let outputs = try await withThrowingTaskGroup(of: SecureBytes.self) { group in
            for _ in 0..<8 {
                group.addTask { try StoreCrypto.open(document, expectedID: document.id, fileKey: fileKey) }
            }
            return try await group.reduce(into: [SecureBytes]()) { $0.append($1) }
        }
        for (index, output) in outputs.enumerated() {
            #expect(try contents(of: output) == marker)
            grants.add(fileID: String(index), plaintext: output, source: .open, expiry: .at(clock.now().addingTimeInterval(1)))
        }
        clock.advance(by: 1)
        #expect(grants.liveGrant("0") == nil)
        #expect(outputs.allSatisfy { $0.wiped })
    }
}
