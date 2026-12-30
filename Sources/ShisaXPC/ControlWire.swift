import Foundation
import ShisaCore
import XPC

enum ControlWire {
    static let kindKey = "kind"
    static let dataKey = "data"
    static let shareKey = "share_v1"
    private static let maxNativeCheckBytes = 16 << 10
    static let serviceKey = "service"
    static let versionKey = "protocol"
    static let oldestVersionKey = "protocol_min"
    static let newestVersionKey = "protocol_max"
    #if DEBUG
    static let testRoleKey = "test_role"
    #endif

    enum Kind: String {
        case hello, request, response
    }

    static func hello(version: Int = controlProtocolVersion, share: Data) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, kindKey, Kind.hello.rawValue)
        xpc_dictionary_set_int64(message, versionKey, Int64(version))
        ModuleTransport.set(share, shareKey, on: message)
        return message
    }

    static func share(in message: xpc_object_t) -> Data? {
        guard let data = ModuleTransport.data(message, shareKey, limit: 32), data.count == 32 else { return nil }
        return data
    }

    static func offer(in message: xpc_object_t) -> ControlHello? {
        guard kind(of: message) == .hello, let version = int(message, versionKey), version > 0 else { return nil }
        var count = 3
        #if DEBUG
        if xpc_dictionary_get_value(message, testRoleKey) != nil {
            guard testRole(of: message) != nil else { return nil }
            count += 1
        }
        #endif
        guard xpc_dictionary_get_count(message) == count else { return nil }
        return ControlHello(version: version)
    }

    #if DEBUG
    static func testRole(of message: xpc_object_t) -> String? {
        string(message, testRoleKey)
    }
    #endif

    static func helloReply(service: String, versions: ClosedRange<Int>, share: Data) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, kindKey, Kind.hello.rawValue)
        xpc_dictionary_set_string(message, serviceKey, service)
        xpc_dictionary_set_int64(message, oldestVersionKey, Int64(versions.lowerBound))
        xpc_dictionary_set_int64(message, newestVersionKey, Int64(versions.upperBound))
        ModuleTransport.set(share, shareKey, on: message)
        return message
    }

    /// The versions that the daemon supports, or nil when `message` is not the reply of `service` to a `hello`.
    static func versions(inHelloReply message: xpc_object_t, service: String) -> ClosedRange<Int>? {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, xpc_dictionary_get_count(message) == 5, kind(of: message) == .hello,
              string(message, serviceKey) == service, let oldest = int(message, oldestVersionKey), let newest = int(message, newestVersionKey),
              oldest > 0, oldest <= newest
        else { return nil }
        return oldest...newest
    }

    static func message(_ kind: Kind, data: Data) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, kindKey, kind.rawValue)
        ModuleTransport.set(data, dataKey, on: message)
        return message
    }

    static func payload(of message: xpc_object_t, expecting expected: Kind, limit: Int) throws -> Data {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, kind(of: message) == expected,
              xpc_dictionary_get_count(message) == 2,
              let data = ModuleTransport.data(message, dataKey, limit: limit)
        else { throw ControlCodingError.malformed }
        return data
    }

    private struct Evidence: Codable {
        let id: CheckID
        let detail: String
        let fix: String?
    }

    static func appendEvidence(_ check: RuntimeCheck?, to data: inout Data) throws {
        guard let check, check.detail.utf8.count <= maxNativeCheckBytes, (check.fix?.utf8.count ?? 0) <= maxNativeCheckBytes else { return }
        var evidence = try ControlCoding.encode(Evidence(id: check.id, detail: check.detail, fix: check.fix))
        defer { evidence.zeroAndClear() }
        guard evidence.count <= maxNativeCheckBytes, data.count + evidence.count + 1 <= ControlCoding.maxMessageBytes else { return }
        var frame = Data(capacity: data.count + evidence.count + 1)
        frame.append(data)
        frame.append(0)
        frame.append(evidence)
        data.zeroAndClear()
        data = frame
    }

    static func splitResponse(_ data: Data) throws -> (json: Data, evidence: Data) {
        guard data.count <= ControlCoding.maxMessageBytes else { throw ControlCodingError.malformed }
        guard let separator = data.firstIndex(of: 0) else { return (data, Data()) }
        let evidence = data.suffix(from: data.index(after: separator))
        guard !evidence.isEmpty, evidence.count <= maxNativeCheckBytes else { throw ControlCodingError.malformed }
        return (data.prefix(upTo: separator), evidence)
    }

    static func response(from data: Data) throws -> ControlResponse {
        let parts = try splitResponse(data)
        let response = try ControlCoding.decode(ControlResponse.self, from: parts.json)
        guard !parts.evidence.isEmpty else { return response }
        let evidence = try ControlCoding.decode(Evidence.self, from: parts.evidence)
        guard case .status(var report) = response,
              report.checks.contains(where: { $0.reference == CheckReference(evidence.id) && $0.status == .fail })
        else { throw ControlCodingError.malformed }
        report.nativeCheck = RuntimeCheck(id: evidence.id, outcome: .doNotMount, detail: evidence.detail, fix: evidence.fix)
        return .status(report)
    }

    static func kind(of message: xpc_object_t) -> Kind? {
        string(message, kindKey).flatMap(Kind.init(rawValue:))
    }

    private static func int(_ message: xpc_object_t, _ key: String) -> Int? {
        guard let value = xpc_dictionary_get_value(message, key), xpc_get_type(value) == XPC_TYPE_INT64 else { return nil }
        return Int(xpc_int64_get_value(value))
    }

    private static func string(_ message: xpc_object_t, _ key: String) -> String? {
        guard let value = xpc_dictionary_get_value(message, key), xpc_get_type(value) == XPC_TYPE_STRING,
              let pointer = xpc_string_get_string_ptr(value)
        else { return nil }
        return String(cString: pointer)
    }
}

extension PeerCheck {
    public func apply(to connection: xpc_connection_t) -> Bool {
        switch self {
        case .requirement(let text):
            return xpc_connection_set_peer_code_signing_requirement(connection, text) == 0
        #if DEBUG
        case .off:
            return true
        #endif
        }
    }
}
