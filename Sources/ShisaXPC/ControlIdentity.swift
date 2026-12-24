import Foundation
import ShisaCore

/// The code identities that the control channel checks, taken from `BuildIdentity` of this build.
public enum ControlIdentity {
    static let identity = BuildIdentity.current

    public static let teamID = BuildIdentity.teamID
    public static let base = identity.base
    public static let app = identity.app
    public static let daemon = identity.daemon
    public static let fileSystem = identity.fileSystemModule
    public static let cli = identity.cli
    public static let machService = identity.machService

    public static func requirement(for identifiers: [String]) -> String {
        identity.requirement(for: identifiers)
    }

    /// What a client of the daemon must be: the app, the CLI or the file system module.
    public static var clientRequirement: String { requirement(for: [app, cli, fileSystem]) }

    /// What the daemon must be, checked by each client.
    public static var daemonRequirement: String { requirement(for: [daemon]) }

    #if DEBUG
    public static let testServicePrefix = "\(teamID).\(base).test."
    #endif
}

/// How one side of a connection checks the other side's code signature.
public enum PeerCheck: Sendable, Equatable {
    case requirement(String)
    #if DEBUG
    case off
    #endif
}

public enum ControlEndpointError: Error, Equatable, CustomStringConvertible {
    case badTestService(String)

    public var description: String {
        switch self {
        case .badTestService(let name): "SHISA_TEST_SERVICE \(name) is not a test service name"
        }
    }
}

/// The Mach service and the peer check for each side of the control channel.
public struct ControlEndpoint: Sendable, Equatable {
    public static let testServiceVariable = "SHISA_TEST_SERVICE"
    #if DEBUG
    /// For tests with `SHISA_TEST_SERVICE`: the role that a client names in `hello`. A daemon that checks code ignores it.
    public static let testRoleVariable = "SHISA_TEST_ROLE"
    #endif

    public let serviceName: String
    public let peerCheck: PeerCheck

    /// How the daemon's listener at this endpoint finds the role of a caller.
    public var admission: CallerAdmission {
        switch peerCheck {
        case .requirement: .control
        #if DEBUG
        case .off: .test
        #endif
        }
    }

    public init(serviceName: String, peerCheck: PeerCheck) {
        self.serviceName = serviceName
        self.peerCheck = peerCheck
    }

    public static func forDaemon(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> ControlEndpoint {
        try testEndpoint(environment) ?? ControlEndpoint(serviceName: ControlIdentity.machService,
                                                         peerCheck: .requirement(ControlIdentity.clientRequirement))
    }

    public static func forClient(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> ControlEndpoint {
        try testEndpoint(environment) ?? ControlEndpoint(serviceName: ControlIdentity.machService,
                                                         peerCheck: .requirement(ControlIdentity.daemonRequirement))
    }

    private static func testEndpoint(_ environment: [String: String]) throws -> ControlEndpoint? {
        #if DEBUG
        guard let name = environment[testServiceVariable], !name.isEmpty else { return nil }
        guard name.hasPrefix(ControlIdentity.testServicePrefix), name.count > ControlIdentity.testServicePrefix.count else {
            throw ControlEndpointError.badTestService(name)
        }
        return ControlEndpoint(serviceName: name, peerCheck: .off)
        #else
        return nil
        #endif
    }
}
