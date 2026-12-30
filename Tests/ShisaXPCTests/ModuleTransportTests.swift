import Foundation
import ShisaFSProtocol
import Testing
import XPC
@testable import ShisaXPC

@Suite struct ModuleTransportTests {
    @Test(arguments: [0, 1, 4096, 2_000_000])
    func readRequiresMatchingSessionRequestSequenceAndGrant(size: Int) throws {
        let client = ModuleHandshake(), server = ModuleHandshake()
        let receiver = try client.establish(peer: server.share, initiator: true)
        let sender = try server.establish(peer: client.share, initiator: false)
        let other = try ModuleHandshake().establish(peer: server.share, initiator: true)
        let marker = Data(repeating: 0xA5, count: size)
        let message = try ModuleWire.encode(ModuleRequest.read(path: "/a", offset: 3, length: size))
        let generation = UUID()
        let sealed = try marker.withUnsafeBytes { try sender.seal($0, request: message, sequence: 7, generation: generation) }
        #expect(sealed.count == size + 28)
        if size > 32 { #expect(sealed.range(of: marker) == nil) }
        let output = try receiver.open(sealed, count: size, request: message, sequence: 7, generation: generation)
        defer { output.wipe() }
        #expect(try output.withUnsafeBytes { Data($0) == marker })
        func rejected(_ payload: Data, by cipher: ModuleCipher, request: Data, sequence: UInt64, grant: UUID) {
            #expect(throws: (any Error).self) {
                try cipher.open(payload, count: size, request: request, sequence: sequence, generation: grant)
            }
        }
        rejected(sealed, by: other, request: message, sequence: 7, grant: generation)
        rejected(sealed, by: receiver, request: message, sequence: 8, grant: generation)
        rejected(sealed, by: receiver, request: message, sequence: 7, grant: UUID())
        for request in [ModuleRequest.read(path: "/b", offset: 3, length: size),
                        .read(path: "/a", offset: 4, length: size), .read(path: "/a", offset: 3, length: size + 1)] {
            rejected(sealed, by: receiver, request: try ModuleWire.encode(request), sequence: 7, grant: generation)
        }
        var changed = sealed
        changed[changed.count - 1] ^= 1
        rejected(changed, by: receiver, request: message, sequence: 7, grant: generation)
        rejected(marker, by: receiver, request: message, sequence: 7, grant: generation)
        receiver.close()
        rejected(sealed, by: receiver, request: message, sequence: 7, grant: generation)
    }

    @Test func refusesMissingHandshakeReplayAndUseAfterClose() throws {
        let server = ModuleServerSession()
        let message = xpc_dictionary_create(nil, nil, 0)
        let reply = xpc_dictionary_create(nil, nil, 0)
        #expect(server.accept(sequence: 1) == nil)
        #expect(throws: ModuleWireError.malformed) { try server.greet(message, reply: reply) }
        ModuleTransport.set(ModuleHandshake().share, ModuleTransport.share, on: message)
        try server.greet(message, reply: reply)
        #expect(throws: ModuleWireError.malformed) { try server.greet(message, reply: reply) }
        #expect(server.accept(sequence: 0) == nil)
        let key = try #require(server.accept(sequence: 2))
        #expect(server.accept(sequence: 1) == nil)
        #expect(server.accept(sequence: 2) == nil)
        server.close()
        #expect(server.accept(sequence: 3) == nil)
        #expect(throws: (any Error).self) {
            try Data([1]).withUnsafeBytes { try key.seal($0, request: Data(), sequence: 3, generation: UUID()) }
        }
    }
}
