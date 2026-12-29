import Foundation

public struct ControlHello: Codable, Equatable, Sendable {
    private enum Operation: String, Codable { case hello }
    private var op: Operation = .hello
    public let v: Int

    public init(version: Int = controlProtocolVersion) {
        v = version
    }

    public func encode(to encoder: Encoder) throws {
        guard v > 0 else { throw ControlCodingError.malformed }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(op, forKey: .op)
        try c.encode(v, forKey: .v)
    }

    public func reply(supported: ClosedRange<Int>) -> ControlHelloReply {
        ControlHelloReply(version: v, supported: supported)
    }
}

public struct ControlHelloReply: Codable, Equatable, Sendable {
    private enum Kind: String, Codable { case hello, error }
    private let kind: Kind
    public let min: Int
    public let max: Int
    public let code: ControlErrorCode?
    public let message: String?

    fileprivate init(version: Int, supported: ClosedRange<Int>) {
        let accepted = supported.contains(version)
        kind = accepted ? .hello : .error
        min = supported.lowerBound
        max = supported.upperBound
        code = accepted ? nil : .unsupportedVersion
        message = accepted ? nil : "Unsupported protocol version."
    }

    public func accepts(_ hello: ControlHello) -> Bool {
        kind == .hello && min > 0 && min <= hello.v && hello.v <= max
    }

    public func encode(to encoder: Encoder) throws {
        guard min > 0, min <= max else { throw ControlCodingError.malformed }
        switch kind {
        case .hello: guard code == nil, message == nil else { throw ControlCodingError.malformed }
        case .error: guard code == .unsupportedVersion, message != nil else { throw ControlCodingError.malformed }
        }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(min, forKey: .min)
        try c.encode(max, forKey: .max)
        try c.encodeIfPresent(code, forKey: .code)
        try c.encodeIfPresent(message, forKey: .message)
    }
}

public enum ControlAdmission: Equatable, Sendable {
    case allowed(ControlRequest)
    case denied(ControlOperation)
    case invalid
    case oversized

    public static func evaluate(_ data: Data, role: CallerRole, subscribed: Bool = false, rules: RoleRules? = nil) -> ControlAdmission {
        let rules = rules ?? role.rules
        guard data.count <= min(rules.limits.maxMessageBytes, ControlCoding.maxMessageBytes) else { return .oversized }
        guard let request = try? ControlCoding.decode(ControlRequest.self, from: data) else { return .invalid }
        guard rules.operations.contains(request.operation) else { return .denied(request.operation) }
        guard !subscribed || ControlOperation.onStream.contains(request.operation) else { return .invalid }
        return .allowed(request)
    }

    public static func denial(_ operation: ControlOperation, role: CallerRole) -> ControlResponse {
        .error(code: .denied, message: "The role \(role) cannot send the request \(operation.rawValue).")
    }

    public static let usage = ControlResponse.error(code: .usage, message: "Invalid request for this connection.")
}

extension ControlResponse {
    public func answers(_ operation: ControlOperation) -> Bool {
        switch (self, operation) {
        case (.error, _), (.backup, .backup), (.status, .status), (.list, .list), (.initialized, .initialize),
             (.entry, .protect), (.entry, .update), (.entry, .delete), (.entry, .undelete),
             (.folder, .protectFolder), (.purged, .purge), (.purgedVersions, .purgeVersions),
             (.unprotected, .unprotect), (.granted, .approve), (.granted, .lease),
             (.groups, .groupList), (.group, .groupAdd), (.group, .groupRemove), (.group, .groupSet),
             (.ok, .groupDelete), (.ok, .lock), (.ok, .reload), (.ok, .shown), (.subscribed, .subscribe):
            true
        default: false
        }
    }
}
