import Darwin
import Foundation

/// When the daemon may remove the hold copy of an update (install spec 6.8): no installer runs, and the
/// registration of the installed module copy has not changed for `quietSeconds` of clock time.
public struct HoldRelease: Equatable, Sendable {
    public static let quietSeconds: TimeInterval = 30
    public static let missingSeconds: TimeInterval = 2

    public enum Step: Equatable, Sendable {
        case wait
        case registerInstalled
        case remove
    }

    private var lastUUID: String?
    private var quietSince: TimeInterval?
    private var missingSince: TimeInterval?
    private var didWaitWithoutMarker = false

    public init() {}

    /// Removes a hold copy that no current marker covers, after one try to register the installed copy, so that `pkd`
    /// is not left without a copy. Returns true when the daemon must wait one tick before it mounts. Only the first
    /// removal after a current marker waits: any process of the user can make the hold folder again and again.
    public mutating func removeWithoutMarker(registerInstalled: () -> Void, remove: () -> Void) -> Bool {
        registerInstalled()
        remove()
        defer { didWaitWithoutMarker = true }
        return !didWaitWithoutMarker
    }

    public mutating func step(installerRunning: Bool, installed: ModuleCopy?, now: TimeInterval) -> Step {
        didWaitWithoutMarker = false
        guard !installerRunning else {
            lastUUID = installed?.uuid
            quietSince = nil
            missingSince = nil
            return .wait
        }
        guard let installed else {
            lastUUID = nil
            quietSince = nil
            let since = missingSince ?? now
            missingSince = since
            guard now - since > Self.missingSeconds else { return .wait }
            missingSince = nil
            return .registerInstalled
        }
        missingSince = nil
        guard installed.uuid == lastUUID, let since = quietSince else {
            lastUUID = installed.uuid
            quietSince = now
            return .wait
        }
        return now - since >= Self.quietSeconds ? .remove : .wait
    }
}

