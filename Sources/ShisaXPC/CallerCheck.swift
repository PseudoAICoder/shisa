import Foundation
import Security
import ShisaCore
import XPC

/// The running program that sent an XPC message, found from the audit token of the message. A process id could name
/// another program by the time of the check.
public struct MessageSender: @unchecked Sendable {
    public let code: SecCode

    public init?(_ message: xpc_object_t) {
        var code: SecCode?
        guard SecCodeCreateWithXPCMessage(message, [], &code) == errSecSuccess, let code else { return nil }
        self.code = code
    }

    /// True when both messages came from the same signed code. Security compares the code, not the process: two
    /// processes of one build are equal.
    public func isSameCode(as other: MessageSender) -> Bool {
        CFEqual(code, other.code)
    }
}

/// A code requirement, compiled once.
public struct CodeRequirement: @unchecked Sendable {
    public let text: String
    private let requirement: SecRequirement

    public init?(_ text: String) {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return nil }
        self.text = text
        self.requirement = requirement
    }

    public func isMet(by sender: MessageSender) -> Bool {
        SecCodeCheckValidity(sender.code, [], requirement) == errSecSuccess
    }
}

/// Who may connect to a listener, and how the listener finds the role of each caller (contract spec 3.2).
public struct CallerAdmission: Sendable {
    struct RoleRequirement: Sendable {
        let role: CallerRole
        let requirement: CodeRequirement
    }

    enum Source: Sendable {
        case code([RoleRequirement])
        #if DEBUG
        case named
        #endif
    }

    /// XPC checks this on each message before the listener gets it.
    public let peerCheck: PeerCheck
    let source: Source

    /// Each role with the code requirement that its programs meet. A requirement that does not compile gives no role.
    public init(peerCheck: PeerCheck, roles: [(role: CallerRole, requirement: String)]) {
        self.peerCheck = peerCheck
        source = .code(roles.compactMap { entry in CodeRequirement(entry.requirement).map { RoleRequirement(role: entry.role, requirement: $0) } })
    }

    #if DEBUG
    /// For tests: checks no code, and takes the role that the client names in `hello`.
    public static let test = CallerAdmission(peerCheck: .off, source: .named)

    private init(peerCheck: PeerCheck, source: Source) {
        self.peerCheck = peerCheck
        self.source = source
    }
    #endif

    /// The programs of this build, on the control service.
    public static var control: CallerAdmission {
        CallerAdmission(peerCheck: .requirement(ControlIdentity.clientRequirement), roles: [
            (.cli, ControlIdentity.requirement(for: [ControlIdentity.cli])),
            (.app, ControlIdentity.requirement(for: [ControlIdentity.app])),
            (.fileSystem, ControlIdentity.requirement(for: [ControlIdentity.fileSystem])),
        ])
    }

    /// The role of the program that sent the first message of a connection.
    func role(ofFirst message: xpc_object_t, onSideChannel: Bool) -> CallerRole? {
        switch source {
        case .code: return codeRole(of: message)
        #if DEBUG
        case .named:
            if onSideChannel { return .fileSystem }
            guard let name = ControlWire.testRole(of: message) else { return .cli }
            return CallerRole(name: name)
        #endif
        }
    }

    /// Whether a later message came from a program with the same role.
    func confirms(_ role: CallerRole, sent message: xpc_object_t) -> Bool {
        switch source {
        case .code: return codeRole(of: message) == role
        #if DEBUG
        case .named: return true
        #endif
        }
    }

    private func codeRole(of message: xpc_object_t) -> CallerRole? {
        guard case .code(let roles) = source, let sender = MessageSender(message) else { return nil }
        return roles.first { $0.requirement.isMet(by: sender) }?.role
    }
}
