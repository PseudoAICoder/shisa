import Foundation
import ShisaCore

/// The reasons in `status` why an update must wait.
public enum HoldReasons {
    static let timeout: TimeInterval = 10

    /// The reasons that the daemon gives now. A daemon that does not run or does not answer has none, so an upgrade can
    /// repair it.
    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard let client = try? DaemonClient.connect(environment: environment) else { return [] }
        defer { client.close() }
        return (try? client.report(timeout: timeout).holdReasons) ?? []
    }

    /// Refuses an upgrade while the daemon gives a reason to wait, and names each reason.
    public static func check(_ reasons: [String]) throws {
        guard !reasons.isEmpty else { return }
        throw ClientError.failure("Shisa cannot upgrade now: \(reasons.map(ShellText.printable).joined(separator: "; ")). Nothing was installed. Run the upgrade again when this ends")
    }
}
