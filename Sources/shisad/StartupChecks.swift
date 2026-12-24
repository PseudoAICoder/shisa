import Darwin
import Foundation
import ShisaApple
import ShisaCore

/// A check of install spec 11 that keeps the vault closed.
struct RuntimeCheckFailure: Error, CustomStringConvertible {
    let check: RuntimeCheck

    var description: String { check.summary }
}

/// The checks that `shisad` runs at each start, before it opens the vault (install spec 11).
struct StartupChecks {
    let layout: InstallLayout
    let placement: InstallPlacement
    let files: any FileStatusProvider
    let validator: any CodeValidating
    let leftovers: @Sendable () -> [String]

    init(layout: InstallLayout = InstallLayout(), placement: InstallPlacement? = nil,
         files: any FileStatusProvider = FileStatusReader(), validator: any CodeValidating = SecurityCodeValidator(),
         leftovers: @escaping @Sendable () -> [String] = { Phase1Leftovers.find() }) {
        self.layout = layout
        self.placement = placement ?? InstallPlacement.current(layout: layout)
        self.files = files
        self.validator = validator
        self.leftovers = leftovers
    }

    func run(home: URL) -> [RuntimeCheck] {
        let oldPlist = layout.oldAgentPlist(home: home)
        return [
            RuntimeChecks.location(placement, layout: layout, files: files),
            RuntimeChecks.codeSignature(placement, layout: layout, validator: validator),
            RuntimeChecks.ownCode(placement, layout: layout, validator: validator),
            RuntimeChecks.epochSettings(SecurityEpochs.runningParsed, layout: layout),
            RuntimeChecks.bundleEpoch(placement.app.flatMap(AppBundle.securityEpoch), built: KeychainConfiguration.securityEpoch,
                                      placement: placement, layout: layout),
            RuntimeChecks.agent(status: nil, oldPlist: oldPlist, oldPlistExists: files.status(oldPlist.path(percentEncoded: false)) != nil,
                                layout: layout),
            RuntimeChecks.phase1Leftovers(leftovers()),
        ]
    }

    /// Logs each check that did not pass, writes an audit line for it, and gives an event for each that keeps the vault
    /// closed to `show`.
    static func report(_ checks: [RuntimeCheck], audit: AuditLog, show: (EventDraft) -> Void) {
        for check in checks where check.outcome != .pass {
            daemonLog("check \(check.outcome == .warn ? "warning" : "FAILED"): \(check.summary)")
            var fields: [String: JSONValue] = ["check": .string(check.name), "outcome": .string(check.outcome.auditName),
                                               "detail": .string(check.detail)]
            if let fix = check.fix { fields["fix"] = .string(fix) }
            audit.record(.runtimeCheck, fields)
            if check.blocksMount { show(.checkFailed(check)) }
        }
    }
}

extension DeviceKeyError {
    var isUnreadableBlob: Bool {
        if case .unreadableBlob = self { return true }
        return false
    }
}

extension VaultDatabaseError {
    var isIntegrityFailure: Bool {
        switch self {
        case .integrity, .malformedRow: true
        default: false
        }
    }
}
