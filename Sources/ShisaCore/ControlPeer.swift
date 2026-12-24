import Foundation

/// The far end of one control connection, as the request handler sees it.
public protocol ControlPeer: Sendable {
    var role: CallerRole { get }

    /// Sends the reply to the request. After `openStream` it sends a new message on the stream.
    @discardableResult
    func send(_ response: ControlResponse) -> Bool

    /// Makes the connection long-lived (contract spec 4.2) and sends `response` as the reply to the request that opened it.
    /// The stream has no idle timeout. Each client request gets one reply from `receive`.
    /// The connection ends when the handler returns.
    func openStream(_ response: ControlResponse, receive: @escaping @Sendable (ControlRequest) -> ControlResponse) -> Bool

    func closeStream()
    func waitForClosure(timeout: TimeInterval) -> Bool
}

/// Answers the requests of one connection. It may block, for example while a prompt is open.
public protocol ControlRequestHandling: Sendable {
    func handle(_ request: ControlRequest, peer: any ControlPeer)
}
