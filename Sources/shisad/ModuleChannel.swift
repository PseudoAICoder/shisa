import Dispatch
import Foundation
import Security
import ShisaCore
import ShisaFSProtocol
import ShisaXPC
import Synchronization
import XPC

/// What the daemon knows about the process on one connection of the module protocol.
enum ModulePeerRole: Equatable {
    case other
    case module(ModuleCopyReport)

    var acceptedModule: Bool {
        if case .module(let report) = self { return report.accepted }
        return false
    }
}

/// The module build that the daemon accepts: the code requirement of the module, and the same requirement pinned to
/// the cdhash of `<daemon app>/Contents/Extensions/ShisaFS.appex`, read once when the daemon starts.
struct ModuleBuildPin: Sendable {
    let daemonApp: String?
    let requirement: CodeRequirement?
    private let pinned: CodeRequirement?

    init(daemonApp: String?, requirement: String) {
        self.daemonApp = daemonApp
        self.requirement = CodeRequirement(requirement)
        let pinnedText = daemonApp.flatMap { Self.cdhash(of: $0 + "/" + ModuleRegistration.bundleSuffix) }
            .flatMap { ModulePin.requirement(base: requirement, cdhash: $0) }
        pinned = pinnedText.flatMap { CodeRequirement($0) }
    }

    func build(of sender: MessageSender) -> ModuleBuildMatch {
        guard let pinned else { return .unknown }
        return pinned.isMet(by: sender) ? .same : .different
    }

    static func cdhash(of path: String) -> [UInt8]? {
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
              SecStaticCodeCheckValidity(staticCode, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let unique = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        return Array(unique)
    }
}

/// One connection of the module protocol.
final class ModulePeer: @unchecked Sendable {
    private struct Known {
        let sender: MessageSender
        let role: ModulePeerRole
    }

    let connection: xpc_connection_t
    let session = ModuleSession()
    let transport = ModuleServerSession()
    private let pin: ModuleBuildPin
    private let known = Mutex<Known?>(nil)

    init(connection: xpc_connection_t, pin: ModuleBuildPin) {
        self.connection = connection
        self.pin = pin
    }

    var knownRole: ModulePeerRole? { known.withLock { $0?.role } }

    /// The role of the program that sent `message`, and whether this call found it out. The first message gets the full
    /// check: the module's requirement, the copy that runs, and the pin of its build (install spec 6.7). Each later
    /// message must come from the same code, which is much faster to check than the requirement. Both use the audit token
    /// of the message.
    func role(of message: xpc_object_t) -> (role: ModulePeerRole, first: Bool) {
        guard let sender = MessageSender(message) else { return (.other, false) }
        return known.withLock { known in
            if let known { return (known.sender.isSameCode(as: sender) ? known.role : .other, false) }
            let role = Self.role(of: sender, pin: pin)
            known = Known(sender: sender, role: role)
            return (role, true)
        }
    }

    static func role(of sender: MessageSender, pin: ModuleBuildPin) -> ModulePeerRole {
        guard pin.requirement?.isMet(by: sender) == true else { return .other }
        let path = codePath(sender.code)
        let build = pin.build(of: sender)
        return .module(ModuleCopyReport(path: path, daemonApp: pin.daemonApp, build: build))
    }

    static func codePath(_ code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        var url: CFURL?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url
        else { return nil }
        let path = (url as URL).standardizedFileURL.path(percentEncoded: false)
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return FileStatusReader.resolved(trimmed) ?? trimmed
    }
}

/// The module protocol on the daemon's control listener (install spec 6.2, 8): messages with
/// `ModuleWire.messageKey` go to `ModuleService`, and only when the peer is our FSKit module from the daemon's own
/// bundle and of the build there (6.5). A module from another copy or build gets `EPERM` and a `module_wrong_copy` audit line, and the volume is
/// unmounted.
final class ModuleChannel: ControlSideChannel {
    private let module: ModuleService
    private let pin: ModuleBuildPin
    private let copies: ModuleCopyGuard
    private let audit: AuditLog?
    private let refused: @Sendable () -> Void
    private let work = DispatchQueue(label: "shisad.module", attributes: .concurrent)
    private let peers = Mutex<[ObjectIdentifier: ModulePeer]>([:])

    final class XPCBox: @unchecked Sendable {
        let object: xpc_object_t
        init(_ object: xpc_object_t) { self.object = object }
    }

    init(module: ModuleService, daemonApp: String?, copies: ModuleCopyGuard, audit: AuditLog?,
         moduleRequirement: String = ControlIdentity.requirement(for: [ControlIdentity.fileSystem]),
         refused: @escaping @Sendable () -> Void) {
        self.module = module
        self.pin = ModuleBuildPin(daemonApp: daemonApp, requirement: moduleRequirement)
        self.copies = copies
        self.audit = audit
        self.refused = refused
    }

    func claims(_ message: xpc_object_t) -> Bool {
        var length = 0
        return xpc_dictionary_get_data(message, ModuleWire.messageKey, &length) != nil
    }

    func receive(_ message: xpc_object_t, on connection: xpc_connection_t) {
        guard let reply = xpc_dictionary_create_reply(message) else { return }
        let peer = peer(for: connection)
        guard identify(peer, by: message).acceptedModule else {
            send(.failure(errno: EPERM), reply: reply, peer: peer)
            return
        }
        guard let encoded = ModuleTransport.data(message, ModuleWire.messageKey),
              let request = try? ModuleWire.decode(ModuleRequest.self, from: encoded) else {
            send(.failure(errno: EINVAL), reply: reply, peer: peer)
            return
        }
        if request == .hello {
            do {
                try peer.transport.greet(message, reply: reply)
                send(.hello(version: ModuleWire.version), reply: reply, peer: peer)
            } catch {
                send(.failure(errno: EIO), reply: reply, peer: peer)
            }
            return
        }
        let sequence = xpc_dictionary_get_uint64(message, ModuleTransport.sequence)
        guard let cipher = peer.transport.accept(sequence: sequence) else {
            send(.failure(errno: EACCES), reply: reply, peer: peer)
            return
        }
        if case .close = request {
            send(module.handle(request, session: peer.session), reply: reply, peer: peer)
            return
        }
        let expected = ModuleTransport.generation(of: message)
        if case .read(_, let offset, let length) = request,
           expected == nil || offset < 0 || !(0...ModuleWire.maxReadLength).contains(length) {
            send(.failure(errno: EACCES), reply: reply, peer: peer)
            return
        }
        let ticket: UUID?
        if case .open(let path, _, _, _) = request {
            guard let reserved = peer.session.beginOpen(path) else {
                send(.failure(errno: ECANCELED), reply: reply, peer: peer)
                return
            }
            ticket = reserved
        } else {
            ticket = nil
        }
        let box = XPCBox(reply)
        work.async { [self] in
            let answer = module.handleAuthenticated(request, session: peer.session, expectedGeneration: expected, openTicket: ticket, opened: {
                ModuleTransport.setGeneration($0, on: box.object)
            }) { bytes, generation in
                guard generation == expected else { throw ModuleWireError.malformed }
                let sealed = try cipher.seal(bytes, request: encoded, sequence: sequence, generation: generation)
                ModuleTransport.set(sealed, ModuleWire.bytesKey, on: box.object)
            }
            send(answer, reply: box.object, peer: peer)
        }
    }

    func closed(_ connection: xpc_connection_t) {
        guard let peer = peers.withLock({ $0.removeValue(forKey: ObjectIdentifier(connection)) }) else { return }
        peer.transport.close()
        module.end(peer.session)
    }

    func broadcast(_ event: ModuleEvent) {
        guard let data = try? ModuleWire.encode(event) else {
            for peer in peers.withLock({ Array($0.values) }) { xpc_connection_cancel(peer.connection) }
            return
        }
        for peer in peers.withLock({ Array($0.values) }) where peer.knownRole?.acceptedModule == true {
            let message = xpc_dictionary_create(nil, nil, 0)
            data.withUnsafeBytes { xpc_dictionary_set_data(message, ModuleWire.messageKey, $0.baseAddress!, $0.count) }
            xpc_connection_send_message(peer.connection, message)
        }
    }

    private func peer(for connection: xpc_connection_t) -> ModulePeer {
        peers.withLock { peers in
            let key = ObjectIdentifier(connection)
            if let known = peers[key] { return known }
            let peer = ModulePeer(connection: connection, pin: pin)
            peers[key] = peer
            return peer
        }
    }

    private func identify(_ peer: ModulePeer, by message: xpc_object_t) -> ModulePeerRole {
        let (role, first) = peer.role(of: message)
        guard first, case .module(let report) = role else { return role }
        let new = copies.record(report)
        guard !report.accepted else { return role }
        if new {
            var fields: [String: JSONValue] = ["detail": .string(report.detail)]
            if let path = report.path { fields["path"] = .string(path) }
            audit?.record(.moduleWrongCopy, fields)
        }
        daemonLog("refusing the module process \(xpc_connection_get_pid(peer.connection)): \(report.check.summary)")
        refused()
        return role
    }

    private func send(_ answer: ModuleReply, reply: xpc_object_t, peer: ModulePeer) {
        if let data = try? ModuleWire.encode(answer) {
            data.withUnsafeBytes { xpc_dictionary_set_data(reply, ModuleWire.messageKey, $0.baseAddress!, $0.count) }
        }
        xpc_connection_send_message(peer.connection, reply)
    }
}
