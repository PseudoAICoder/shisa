import CryptoKit
import Foundation
import ShisaCore
import ShisaFSProtocol
import Synchronization
import XPC

/// The caller must wipe a successful read after copying its bytes to FSKit.
public struct ModuleAnswer: Sendable {
    public let reply: ModuleReply
    public let bytes: SecureBytes?
    public let generation: UUID?

    public init(reply: ModuleReply, bytes: SecureBytes? = nil, generation: UUID? = nil) {
        self.reply = reply
        self.bytes = bytes
        self.generation = generation
    }
}

package enum ModuleTransport {
    package static let share = "shisa.fs.share"
    package static let sequence = "shisa.fs.sequence"
    package static let generation = "shisa.fs.generation"

    package static func set(_ data: Data, _ key: String, on message: xpc_object_t) {
        data.withUnsafeBytes { xpc_dictionary_set_data(message, key, $0.baseAddress!, $0.count) }
    }

    package static func data(_ message: xpc_object_t, _ key: String, limit: Int = ModuleWire.maxMessageBytes) -> Data? {
        var length = 0
        guard let base = xpc_dictionary_get_data(message, key, &length), length <= limit else { return nil }
        return Data(bytes: base, count: length)
    }

    package static func setGeneration(_ id: UUID, on message: xpc_object_t) {
        withUnsafeBytes(of: id.uuid) { set(Data($0), generation, on: message) }
    }

    package static func generation(of message: xpc_object_t) -> UUID? {
        guard let bytes = data(message, generation, limit: 16), bytes.count == 16 else { return nil }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

package struct ModuleHandshake: Sendable {
    private let secret = Curve25519.KeyAgreement.PrivateKey()
    package init() {}
    package var share: Data { secret.publicKey.rawRepresentation }

    package func establish(peer: Data, initiator: Bool) throws -> ModuleCipher {
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try secret.sharedSecretFromKeyAgreement(with: remote)
        let transcript = initiator ? share + peer : peer + share
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                sharedInfo: Data("shisa.fs.v2/read".utf8), outputByteCount: 32)
        return try ModuleCipher(key)
    }
}

package final class ModuleCipher: Sendable {
    private let key: SecureBytes

    fileprivate init(_ derived: SymmetricKey) throws {
        key = try derived.withUnsafeBytes { try SecureBytes(copying: $0) }
    }

    package func close() { key.wipe() }

    private func aad(_ request: Data, sequence: UInt64, generation: UUID) -> Data {
        withUnsafeBytes(of: sequence.bigEndian) { Data($0) } +
            withUnsafeBytes(of: generation.uuid) { Data($0) } + request
    }

    package func seal(_ bytes: UnsafeRawBufferPointer, request: Data, sequence: UInt64, generation: UUID) throws -> Data {
        let context = aad(request, sequence: sequence, generation: generation)
        return try key.withUnsafeBytes {
            try StoreCrypto.sealLocked(bytes, using: SymmetricKey(data: $0), authenticating: context)
        }
    }

    func open(_ ciphertext: Data, count: Int, request: Data, sequence: UInt64, generation: UUID) throws -> SecureBytes {
        guard (0...ModuleWire.maxReadLength).contains(count), ciphertext.count == count + 28 else {
            throw ModuleWireError.malformed
        }
        let context = aad(request, sequence: sequence, generation: generation)
        let output = try SecureBytes(count: count)
        try key.withUnsafeBytes {
            try StoreCrypto.openLocked(ciphertext, using: SymmetricKey(data: $0), authenticating: context, into: output)
        }
        return output
    }
}

package final class ModuleServerSession: Sendable {
    private struct State {
        var cipher: ModuleCipher?
        var last: UInt64 = 0
        var closed = false
    }
    private let state = Mutex(State())

    package init() {}

    package func greet(_ message: xpc_object_t, reply: xpc_object_t) throws {
        guard let peer = ModuleTransport.data(message, ModuleTransport.share, limit: 32) else { throw ModuleWireError.malformed }
        let handshake = ModuleHandshake()
        try state.withLock {
            guard !$0.closed, $0.cipher == nil else { throw ModuleWireError.malformed }
            $0.cipher = try handshake.establish(peer: peer, initiator: false)
        }
        ModuleTransport.set(handshake.share, ModuleTransport.share, on: reply)
    }

    package func accept(sequence: UInt64) -> ModuleCipher? {
        state.withLock {
            guard !$0.closed, sequence > $0.last, let cipher = $0.cipher else { return nil }
            $0.last = sequence
            return cipher
        }
    }

    package func close() {
        state.withLock {
            $0.closed = true
            $0.cipher?.close()
            $0.cipher = nil
        }
    }
}
