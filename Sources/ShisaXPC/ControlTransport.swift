import CryptoKit
import Foundation
import ShisaCore
import XPC

struct ControlHandshake {
    private let secret = Curve25519.KeyAgreement.PrivateKey()
    var share: Data { secret.publicKey.rawRepresentation }

    func establish(peer: Data, service: String, version: Int, supported: ClosedRange<Int>, initiator: Bool) throws -> ControlTransport {
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try secret.sharedSecretFromKeyAgreement(with: remote)
        var transcript = initiator ? share + peer : peer + share
        for value in [version, supported.lowerBound, supported.upperBound] {
            withUnsafeBytes(of: Int64(value).bigEndian) { transcript.append(contentsOf: $0) }
        }
        transcript.append(contentsOf: service.utf8)
        func key(_ kind: ControlWire.Kind) throws -> SecureBytes {
            let derived = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: transcript,
                sharedInfo: Data("shisa.control.v1/\(kind.rawValue)".utf8), outputByteCount: 32
            )
            return try derived.withUnsafeBytes { try SecureBytes(copyingForControl: $0) }
        }
        return try ControlTransport(request: key(.request), response: key(.response), initiator: initiator)
    }
}

final class ControlTransport {
    private let outgoing: SecureBytes
    private let incoming: SecureBytes
    private let sendKind: ControlWire.Kind
    private let receiveKind: ControlWire.Kind
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    fileprivate init(request: SecureBytes, response: SecureBytes, initiator: Bool) {
        outgoing = initiator ? request : response
        incoming = initiator ? response : request
        sendKind = initiator ? .request : .response
        receiveKind = initiator ? .response : .request
    }

    func close() {
        incoming.wipe()
        outgoing.wipe()
    }

    static func context(after sequence: UInt64) throws -> Data {
        guard sequence < UInt64.max else { throw ControlCodingError.malformed }
        return withUnsafeBytes(of: (sequence + 1).bigEndian) { Data($0) }
    }

    func seal(_ data: Data) throws -> xpc_object_t {
        let context = try Self.context(after: sent)
        let box = try outgoing.withUnsafeBytes {
            try AES.GCM.seal(data, using: SymmetricKey(data: $0), authenticating: context)
        }
        guard let ciphertext = box.combined else { throw ControlCodingError.malformed }
        sent += 1
        return ControlWire.message(sendKind, data: ciphertext)
    }

    func open<T>(_ message: xpc_object_t, limit: Int, decode: (Data) throws -> T) throws -> T {
        let context = try Self.context(after: received)
        let ciphertext = try ControlWire.payload(of: message, expecting: receiveKind, limit: limit + 28)
        guard ciphertext.count >= 28 else { throw ControlCodingError.malformed }
        let cleartext = try SecureBytes(controlCount: ciphertext.count - 28)
        try incoming.withUnsafeBytes {
            try StoreCrypto.openLocked(ciphertext, using: SymmetricKey(data: $0), authenticating: context, into: cleartext)
        }
        received += 1
        let data = try cleartext.withUnsafeMutableBytes {
            Data(bytesNoCopy: $0.baseAddress!, count: $0.count, deallocator: .custom { [cleartext] _, _ in
                withExtendedLifetime(cleartext) {}
            })
        }
        return try decode(data)
    }
}
