import Foundation

/// What a connection to the daemon may do, found from the code that sent its messages (contract spec 3.2).
public enum CallerRole: Hashable, Sendable, CustomStringConvertible {
    case cli
    case app
    case fileSystem
    public static let fixed: [CallerRole] = [.cli, .app, .fileSystem]

    /// A role that comes from the build, by its name in the contract.
    public init?(name: String) {
        guard let role = Self.fixed.first(where: { $0.description == name }) else { return nil }
        self = role
    }

    public var description: String {
        switch self {
        case .cli: "cli"
        case .app: "app"
        case .fileSystem: "file_system"
        }
    }
}

public struct RoleLimits: Equatable, Sendable {
    public var maxMessageBytes: Int
    /// How long a connection that carries one request at a time may stay without a request.
    public var idleTimeout: TimeInterval
    public var maxConnections: Int

    public init(maxMessageBytes: Int = ControlCoding.maxMessageBytes, idleTimeout: TimeInterval = 10, maxConnections: Int = 32) {
        self.maxMessageBytes = maxMessageBytes
        self.idleTimeout = idleTimeout
        self.maxConnections = maxConnections
    }
}

/// One row of the role table: the control requests of a role, the protocol versions that its programs may speak, and
/// the limits of its connections.
public struct RoleRules: Equatable, Sendable {
    public var operations: Set<ControlOperation>
    public var versions: ClosedRange<Int>
    public var limits: RoleLimits

    static let thisBuild = controlProtocolVersion...controlProtocolVersion

    static let cli = RoleRules(operations: Set(ControlOperation.allCases).subtracting([.shown]), versions: thisBuild, limits: RoleLimits())

    static let app = RoleRules(
        operations: [
            .backup, .status, .list, .groupList, .subscribe, .shown, .lock, .reload, .initialize,
            .protect, .protectFolder, .update, .unprotect, .delete, .undelete, .purge, .purgeVersions, .approve,
            .groupAdd, .groupRemove, .groupDelete, .groupSet,
        ],
        versions: thisBuild, limits: RoleLimits()
    )

    static let noControlRequests = RoleRules(operations: [], versions: thisBuild, limits: RoleLimits())
}

extension CallerRole {
    public var rules: RoleRules {
        switch self {
        case .cli: .cli
        case .app: .app
        case .fileSystem: .noControlRequests
        }
    }

    public func allows(_ operation: ControlOperation) -> Bool {
        rules.operations.contains(operation)
    }
}

/// What the daemon says when a message has a protocol version that it does not support. It names the range.
public enum ProtocolVersionText {
    public static func unsupported(_ version: Int?, supported: ClosedRange<Int>) -> String {
        let range = supported.count == 1 ? "version \(supported.lowerBound)" : "versions \(supported.lowerBound) to \(supported.upperBound)"
        return "unsupported protocol version \(version.map(String.init) ?? "(none given)"); the daemon supports \(range)"
    }
}
