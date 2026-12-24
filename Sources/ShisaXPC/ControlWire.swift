import Foundation
import ShisaCore
import XPC

/// The XPC messages of the control channel (install spec 8). A `hello` has its kind and the protocol version of the
/// client. The reply has the name of the service and the range of versions that the daemon supports for the client's
/// role. A request or response has its kind and one `data` value that holds the `ControlProtocol` JSON.
enum ControlWire {
    static let kindKey = "kind"
    static let dataKey = "data"
    static let nativeCheckKey = "native_check"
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

    enum Payload {
        case data(Data)
        case tooLarge(Int)
        case malformed
    }

    static func hello(version: Int = controlProtocolVersion) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, kindKey, Kind.hello.rawValue)
        xpc_dictionary_set_int64(message, versionKey, Int64(version))
        return message
    }

    static func offer(in message: xpc_object_t) -> ControlHello? {
        guard kind(of: message) == .hello, let version = int(message, versionKey), version > 0 else { return nil }
        var count = 2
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

    static func helloReply(service: String, versions: ClosedRange<Int>) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, kindKey, Kind.hello.rawValue)
        xpc_dictionary_set_string(message, serviceKey, service)
        xpc_dictionary_set_int64(message, oldestVersionKey, Int64(versions.lowerBound))
        xpc_dictionary_set_int64(message, newestVersionKey, Int64(versions.upperBound))
        return message
    }

    /// The versions that the daemon supports, or nil when `message` is not the reply of `service` to a `hello`.
    static func versions(inHelloReply message: xpc_object_t, service: String) -> ClosedRange<Int>? {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, xpc_dictionary_get_count(message) == 4, kind(of: message) == .hello,
              string(message, serviceKey) == service, let oldest = int(message, oldestVersionKey), let newest = int(message, newestVersionKey),
              oldest > 0, oldest <= newest
        else { return nil }
        return oldest...newest
    }

    static func message(_ kind: Kind, data: Data, nativeCheck: RuntimeCheck? = nil) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, kindKey, kind.rawValue)
        let value = data.withUnsafeBytes { bytes in
            bytes.baseAddress.map { xpc_data_create($0, bytes.count) } ?? xpc_data_create(nil, 0)
        }
        xpc_dictionary_set_value(message, dataKey, value)
        if kind == .response, let check = nativeCheck,
           fitsNativeCheck(id: check.id.rawValue, detail: check.detail, fix: check.fix, payloadBytes: data.count) {
            let evidence = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(evidence, "id", check.id.rawValue)
            xpc_dictionary_set_string(evidence, "detail", check.detail)
            if let fix = check.fix { xpc_dictionary_set_string(evidence, "fix", fix) }
            xpc_dictionary_set_value(message, nativeCheckKey, evidence)
        }
        return message
    }

    static func payload(of message: xpc_object_t, expecting expected: Kind, limit: Int) -> Payload {
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, kind(of: message) == expected,
              let value = xpc_dictionary_get_value(message, dataKey), xpc_get_type(value) == XPC_TYPE_DATA
        else { return .malformed }
        let hasEvidence = expected == .response && xpc_dictionary_get_value(message, nativeCheckKey) != nil
        guard xpc_dictionary_get_count(message) == (hasEvidence ? 3 : 2) else { return .malformed }
        let length = xpc_data_get_length(value)
        guard length <= limit else { return .tooLarge(length) }
        guard length > 0, let bytes = xpc_data_get_bytes_ptr(value) else { return .data(Data()) }
        return .data(Data(bytes: bytes, count: length))
    }

    static func response(_ response: ControlResponse, withEvidenceFrom message: xpc_object_t) -> ControlResponse? {
        guard let evidence = xpc_dictionary_get_value(message, nativeCheckKey) else { return response }
        guard case .status(var report) = response, xpc_get_type(evidence) == XPC_TYPE_DICTIONARY,
              let rawID = string(evidence, "id", limit: maxNativeCheckBytes), let id = CheckID(rawValue: rawID),
              let detail = string(evidence, "detail", limit: maxNativeCheckBytes),
              report.checks.contains(where: { $0.reference == CheckReference(id) && $0.status == .fail }),
              let data = xpc_dictionary_get_value(message, dataKey), xpc_get_type(data) == XPC_TYPE_DATA
        else { return nil }
        let fix = string(evidence, "fix", limit: maxNativeCheckBytes)
        guard xpc_dictionary_get_count(evidence) == (fix == nil ? 2 : 3),
              fitsNativeCheck(id: rawID, detail: detail, fix: fix, payloadBytes: xpc_data_get_length(data))
        else { return nil }
        report.nativeCheck = RuntimeCheck(id: id, outcome: .doNotMount, detail: detail, fix: fix)
        return .status(report)
    }

    private static func fitsNativeCheck(id: String, detail: String, fix: String?, payloadBytes: Int) -> Bool {
        let bytes = id.utf8.count + detail.utf8.count + (fix?.utf8.count ?? 0)
        return bytes <= maxNativeCheckBytes && bytes <= ControlCoding.maxMessageBytes - payloadBytes
    }

    static func kind(of message: xpc_object_t) -> Kind? {
        string(message, kindKey).flatMap(Kind.init(rawValue:))
    }

    private static func int(_ message: xpc_object_t, _ key: String) -> Int? {
        guard let value = xpc_dictionary_get_value(message, key), xpc_get_type(value) == XPC_TYPE_INT64 else { return nil }
        return Int(xpc_int64_get_value(value))
    }

    private static func string(_ message: xpc_object_t, _ key: String, limit: Int = Int.max) -> String? {
        guard let value = xpc_dictionary_get_value(message, key), xpc_get_type(value) == XPC_TYPE_STRING,
              xpc_string_get_length(value) <= limit, let pointer = xpc_string_get_string_ptr(value)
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
