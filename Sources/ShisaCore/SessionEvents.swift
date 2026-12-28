import Foundation

public enum SessionEvent: String, Sendable, CaseIterable {
    case screenLock = "screen_lock"
    case sleep
    case userSwitch = "user_switch"

    var endReason: GrantEndReason {
        switch self {
        case .screenLock: .screenLock
        case .sleep: .sleep
        case .userSwitch: .userSwitch
        }
    }
}

/// Applies each grant's lock policy when the screen locks, the Mac sleeps, or the user switches accounts.
/// The audit log records each grant that ends and the event that ended it.
public struct SessionEventHandler: Sendable {
    let grants: GrantTable
    let audit: AuditLog?
    let pathForFileID: @Sendable (String) -> String?

    public init(grants: GrantTable, audit: AuditLog?, pathForFileID: @escaping @Sendable (String) -> String?) {
        self.grants = grants
        self.audit = audit
        self.pathForFileID = pathForFileID
    }

    @discardableResult
    public func handle(_ event: SessionEvent) -> [EndedGrant] {
        let ended = grants.endForScreenLock(reason: event.endReason)
        for grant in ended {
            audit?.record(.grantEnd, file: pathForFileID(grant.fileID),
                          ["reason": .string(grant.reason.rawValue), "source": .string(grant.source.rawValue)])
        }
        return ended
    }
}
