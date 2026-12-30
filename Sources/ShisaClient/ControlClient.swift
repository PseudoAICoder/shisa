import Foundation
import ShisaCore
import ShisaXPC

/// One connection to the daemon. Each call blocks until the daemon answers, which can be as long as a Touch ID prompt
/// shows, so an app calls it off the main actor.
public protocol ControlClient: Sendable {
    func send(_ request: ControlRequest) throws
    /// The next response. An error response of the daemon is thrown as a `ClientError`.
    func receive(timeout: TimeInterval?) throws -> ControlResponse
    /// Opens the event stream on this connection, which then carries nothing else.
    func subscribe(after: Int?) throws -> any EventStream
    func close()
}

public struct Catalog: Equatable, Sendable {
    public var items: [ListItem]
    public var folders: [VaultFolder]
    public var groups: [GroupInfo]

    public init(items: [ListItem] = [], folders: [VaultFolder] = [], groups: [GroupInfo] = []) {
        self.items = items
        self.folders = folders
        self.groups = groups
    }
}

extension StatusReport {
    var clientRefusal: (code: ControlErrorCode, message: String)? {
        guard let refusal = vault.refusal else { return nil }
        guard let nativeCheck, nativeCheck.blocksMount, nativeCheck.result == vault.check else { return refusal }
        return (refusal.code, [nativeCheck.detail, nativeCheck.fix].compactMap { $0 }.joined(separator: " "))
    }
}

extension ControlClient {
    public func receive() throws -> ControlResponse { try receive(timeout: nil) }

    public func call(_ request: ControlRequest, timeout: TimeInterval? = nil) throws -> ControlResponse {
        try send(request)
        return try receive(timeout: timeout)
    }

    /// The daemon's report, also when the vault is not open.
    public func report(timeout: TimeInterval? = nil) throws -> StatusReport {
        guard case .status(let report) = try call(.status, timeout: timeout) else { throw ClientError.failure("unexpected reply to status") }
        return report
    }

    /// The report of an open vault. Throws the reason when the vault is not open.
    public func openReport(timeout: TimeInterval? = nil) throws -> StatusReport {
        let report = try report(timeout: timeout)
        if let refusal = report.clientRefusal { throw ClientError(code: refusal.code, message: refusal.message, check: report.vault.check?.reference) }
        return report
    }

    public func catalog(timeout: TimeInterval? = nil) throws -> Catalog {
        guard case .list(let items, let folders, let groups) = try call(.list, timeout: timeout) else { throw ClientError.failure("unexpected reply to list") }
        return Catalog(items: items, folders: folders, groups: groups)
    }
}

/// The connection to the genuine daemon over its XPC service.
public struct DaemonClient: ControlClient {
    private let connection: XPCControlClient

    private init(connection: XPCControlClient) {
        self.connection = connection
    }

    /// The installer always verifies the installed daemon, including in a Debug build.
    public static func installedReport(timeout: TimeInterval) throws -> StatusReport {
        let client = try connect(environment: [:])
        defer { client.close() }
        return try client.openReport(timeout: timeout)
    }

    public static func connect(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> DaemonClient {
        let endpoint: ControlEndpoint
        do {
            endpoint = try ControlEndpoint.forClient(environment: environment)
        } catch {
            throw ClientError.usage(String(describing: error))
        }
        do {
            return DaemonClient(connection: try XPCControlClient.connect(endpoint))
        } catch let error as XPCControlClientError where error.isUnsupportedVersion {
            throw ClientError(code: .unsupportedVersion, message: error.description)
        } catch {
            throw ClientError.daemonNotRunning
        }
    }

    public func send(_ request: ControlRequest) throws {
        do {
            try connection.send(request)
        } catch XPCControlClientError.tooLarge(let count) {
            throw ClientError.usage("the request has \(count) bytes; the limit is \(ControlCoding.maxMessageBytes)")
        } catch {
            throw ClientError.failure("lost the connection to the daemon")
        }
    }

    public func receive(timeout: TimeInterval?) throws -> ControlResponse {
        let response: ControlResponse
        do {
            response = try connection.receive(timeout: timeout)
        } catch XPCControlClientError.closed {
            throw ClientError.failure("the daemon closed the connection")
        } catch {
            throw ClientError.failure(String(describing: error))
        }
        if case .error(let code, let message, let check) = response { throw ClientError(code: code, message: message, check: check) }
        return response
    }

    public func subscribe(after: Int?) throws -> any EventStream {
        do {
            return DaemonEventStream(subscription: try connection.subscribe(after: after, timeout: XPCControlClient.helloTimeout))
        } catch {
            throw DaemonEventStream.clientError(error)
        }
    }

    public func close() {
        connection.close()
    }
}
