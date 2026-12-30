import Foundation
import ShisaCore
import Testing
import XPC
@testable import ShisaXPC

@Suite struct ControlTransportTests {
    static func pair(service: String = "test", version: Int = 6, supported: ClosedRange<Int> = 6...6) throws -> (ControlTransport, ControlTransport) {
        let client = ControlHandshake()
        let server = ControlHandshake()
        return try (
            client.establish(peer: server.share, service: "test", version: 6, supported: 6...6, initiator: true),
            server.establish(peer: client.share, service: service, version: version, supported: supported, initiator: false)
        )
    }

    @Test func bindsServiceVersionAndSupportedRange() throws {
        for (client, server) in try [Self.pair(service: "other"), Self.pair(version: 5), Self.pair(supported: 5...6)] {
            let message = try client.seal(Data([1]))
            #expect(throws: (any Error).self) { try server.open(message, limit: 1) { $0 } }
        }
    }

    @Test func protectsBothDirectionsAndRejectsReplayTamperingAndReordering() throws {
        let (client, server) = try Self.pair()
        let clear = Data("private file content and recovery material".utf8)
        let first = try client.seal(clear)
        let second = try client.seal(clear)
        var ciphertext = try ControlWire.payload(of: first, expecting: .request, limit: 128)
        #expect(ciphertext.range(of: clear) == nil)
        let reflected = ControlWire.message(.response, data: ciphertext)
        #expect(throws: (any Error).self) { try client.open(reflected, limit: 128) { $0 } }
        ciphertext[0] ^= 1
        let damaged = ControlWire.message(.request, data: ciphertext)
        for bad in [second, damaged, ControlWire.message(.request, data: clear)] {
            #expect(throws: (any Error).self) { try server.open(bad, limit: 128) { $0 } }
        }
        #expect(try server.open(first, limit: 128) { $0 } == clear)
        #expect(throws: (any Error).self) { try server.open(first, limit: 128) { $0 } }
        #expect(try server.open(second, limit: 128) { $0 } == clear)
        let reply = try server.seal(clear)
        #expect(try client.open(reply, limit: 128) { $0 } == clear)
        #expect(throws: (any Error).self) { try client.open(reply, limit: 128) { $0 } }
        client.close()
        #expect(throws: SecureBytesError.wiped) { try client.seal(clear) }
        #expect(throws: SecureBytesError.wiped) { try client.open(reply, limit: 128) { $0 } }
    }

    @Test func recoveryAndFileContentStayInsideTheEncryptedPayload() throws {
        let (client, server) = try Self.pair()
        let content = Data("ordinary file bytes for control transfer".utf8)
        let request = ControlRequest.protect(path: "~/private-file", groups: [], content: content)
        let message = try client.seal(ControlCoding.encode(request))
        let payload = try ControlWire.payload(of: message, expecting: .request, limit: 1024)
        #expect(payload.range(of: content.base64EncodedData()) == nil)
        #expect(payload.range(of: Data("~/private-file".utf8)) == nil)
        #expect(try server.open(message, limit: 1024) { try ControlCoding.decode(ControlRequest.self, from: $0) } == request)

        let recovery = "test-only-recovery-value"
        let response = ControlResponse.initialized(recoveryKey: recovery)
        let reply = try server.seal(ControlCoding.encode(response))
        let result = try ControlWire.payload(of: reply, expecting: .response, limit: 1024)
        #expect(result.range(of: Data(recovery.utf8)) == nil)
        #expect(try client.open(reply, limit: 1024, decode: ControlWire.response) == response)
    }

    @Test func missingAndInvalidSharesFailClosed() throws {
        let fixture = ListenerFixture()
        for size in [0, 31, 32, 33] {
            let raw = fixture.raw()
            let hello = ControlWire.hello(share: Data(count: max(1, size)))
            if size == 0 { xpc_dictionary_set_value(hello, ControlWire.shareKey, nil) }
            raw.send(hello)
            #expect(raw.next() == nil)
            #expect(raw.waitUntilClosed())
            let fake = FakeService { name in
                let reply = ControlWire.helloReply(service: name, versions: 6...6, share: Data(count: max(1, size)))
                if size == 0 { xpc_dictionary_set_value(reply, ControlWire.shareKey, nil) }
                return reply
            }
            #expect(throws: XPCControlClientError.self) {
                try XPCControlClient.connect(to: .endpoint(fake.endpoint, name: fake.name), peerCheck: .off)
            }
            #expect(fake.messages == ["hello:kind,protocol,share_v1"])
        }
    }

    @Test func counterNeverWraps() throws {
        #expect(try ControlTransport.context(after: .max - 1) == Data(repeating: 255, count: 8))
        #expect(throws: ControlCodingError.malformed) { try ControlTransport.context(after: .max) }
    }

    @Test func refusesUnencryptedRequestsAfterHello() throws {
        let fixture = ListenerFixture()
        let raw = fixture.raw()
        raw.sendHello()
        _ = try #require(raw.next())
        raw.send(ControlWire.message(.request, data: try ControlCoding.encode(ControlRequest.lock)))
        #expect(raw.next() == nil)
        #expect(raw.waitUntilClosed())
        #expect(fixture.handler.count == 0)
    }
}
