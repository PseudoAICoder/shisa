import Darwin
import Foundation
import Security

/// One result of the checks in install spec 11. `shisad` runs them at each start; `shisa doctor` prints them.
public struct RuntimeCheck: Equatable, Sendable {
    /// What a failure means for the daemon: `doNotMount` keeps the vault closed, `exit` stops the daemon.
    public enum Outcome: Equatable, Sendable {
        case pass
        case warn
        case doNotMount
        case exit

        /// The `outcome` of a `runtime_check` line in the audit log.
        public var auditName: String {
            switch self {
            case .pass: "pass"
            case .warn: "warn"
            case .doNotMount: "do_not_mount"
            case .exit: "exit"
            }
        }
    }

    public let id: CheckID
    public var name: String { id.name }
    public var result: CheckResult {
        switch outcome {
        case .pass: id.result(.pass)
        case .warn: id.result(.warn)
        case .doNotMount, .exit: id.result(.fail)
        }
    }
    public var outcome: Outcome
    public var detail: String
    public var fix: String?
    public var requiresLoginItemApproval: Bool

    public init(id: CheckID, outcome: Outcome, detail: String, fix: String? = nil, requiresLoginItemApproval: Bool = false) {
        self.requiresLoginItemApproval = requiresLoginItemApproval
        self.id = id
        self.outcome = outcome
        self.detail = detail
        self.fix = fix
    }

    public var blocksMount: Bool { outcome == .doNotMount || outcome == .exit }

    /// One line for a log, an audit field or the daemon's refusal message.
    public var summary: String {
        var text = "\(name): \(detail)"
        if let fix { text += ". Fix: \(fix)" }
        return text
    }
}

public enum CodeValidity: Equatable, Sendable {
    case valid
    case invalid(String)
}

/// Code signature checks with the Security framework (install spec 11, rows 2 and 3).
public protocol CodeValidating: Sendable {
    /// `SecStaticCodeCheckValidity` with strict validation and nested code, against `requirement`.
    func checkBundle(at path: String, requirement: String) -> CodeValidity
    /// `SecCodeCheckValidity` on `SecCodeCopySelf`, against `requirement`.
    func checkSelf(requirement: String) -> CodeValidity
}

public struct SecurityCodeValidator: CodeValidating {
    public init() {}

    public func checkBundle(at path: String, requirement: String) -> CodeValidity {
        var staticCode: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &staticCode)
        guard created == errSecSuccess, let staticCode else { return .invalid("cannot read the signature of \(path) (\(created))") }
        guard let compiled = Self.requirement(requirement) else { return .invalid("the requirement does not compile") }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(staticCode, flags, compiled, &error)
        return status == errSecSuccess ? .valid : .invalid(Self.describe(status, error))
    }

    public func checkSelf(requirement: String) -> CodeValidity {
        var code: SecCode?
        let copied = SecCodeCopySelf([], &code)
        guard copied == errSecSuccess, let code else { return .invalid("cannot read this process's signature (\(copied))") }
        guard let compiled = Self.requirement(requirement) else { return .invalid("the requirement does not compile") }
        var error: Unmanaged<CFError>?
        let status = SecCodeCheckValidityWithErrors(code, [], compiled, &error)
        return status == errSecSuccess ? .valid : .invalid(Self.describe(status, error))
    }

    static func requirement(_ text: String) -> SecRequirement? {
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &compiled) == errSecSuccess else { return nil }
        return compiled
    }

    static func describe(_ status: OSStatus, _ error: Unmanaged<CFError>?) -> String {
        let message = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "OSStatus \(status)"
        guard let error = error?.takeRetainedValue() else { return message }
        return "\(message): \(CFErrorCopyDescription(error) as String)"
    }
}

/// The checks of install spec 11 as pure functions of their inputs, so that tests can give any file system state.
public enum RuntimeChecks {
    public static let maxListedProblems = 5

    static func reinstallFix(_ layout: InstallLayout) -> String {
        "Remove the damaged app (`\(ShellText.command("sudo rm -rf", [layout.appPath]))`), then install Shisa again with its pkg "
            + "(`sudo installer -pkg <Shisa pkg> -target /`). Remove only the app: the vault and the protected files stay as they are"
    }

    /// Row 1: the bundle is at the install location, and each folder from the bundle up to `/`, and each file in the
    /// bundle, is owned by root and has no group or other write. A Debug build outside the install location only warns.
    public static func location(_ placement: InstallPlacement, layout: InstallLayout,
                                files: any FileStatusProvider = FileStatusReader()) -> RuntimeCheck {
        let id = CheckID.installLocation
        switch placement {
        case .noBundle(let executable):
            if layout.flavor == .debug {
                return RuntimeCheck(id: id, outcome: .warn, detail: "not installed: \(executable) is not in an app bundle (Debug build, allowed for development)")
            }
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "\(executable) is not in the Shisa app bundle", fix: reinstallFix(layout))
        case .elsewhere(let app):
            if layout.flavor == .debug {
                return RuntimeCheck(id: id, outcome: .warn, detail: "not installed: running from \(app), not \(layout.appPath) (Debug build, allowed for development)")
            }
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "the app is at \(app), not at \(layout.appPath)", fix: reinstallFix(layout))
        case .installed(let app):
            let problems = ownershipProblems(app: app, files: files)
            guard problems.isEmpty else {
                var listed = problems.prefix(maxListedProblems).joined(separator: "; ")
                if problems.count > maxListedProblems { listed += "; and \(problems.count - maxListedProblems) more" }
                return RuntimeCheck(id: id, outcome: .doNotMount, detail: listed, fix: reinstallFix(layout))
            }
            return RuntimeCheck(id: id, outcome: .pass, detail: "\(app), owned by root up to /, no group or other write")
        }
    }

    static func ancestors(of path: String) -> [String] {
        var chain: [String] = []
        var current = path
        while true {
            chain.append(current)
            guard current != "/" else { break }
            let parent = (current as NSString).deletingLastPathComponent
            current = parent.isEmpty ? "/" : parent
        }
        return chain
    }

    static func ownershipProblems(app: String, files: any FileStatusProvider) -> [String] {
        var problems: [String] = []
        for folder in ancestors(of: app) {
            guard let status = files.status(folder) else {
                problems.append("\(folder) is missing")
                continue
            }
            if status.kind != .directory { problems.append("\(folder) is not a folder") }
            if status.owner != 0 { problems.append("\(folder) is owned by uid \(status.owner), not root") }
            if status.groupOrOtherCanWrite { problems.append("\(folder) has mode \(String(status.mode, radix: 8)): group or other can write") }
        }
        guard let entries = files.entries(under: app) else {
            problems.append("cannot list \(app)")
            return problems
        }
        for path in entries {
            guard let status = files.status(path) else { continue }
            if status.owner != 0 { problems.append("\(path) is owned by uid \(status.owner), not root") }
            if status.kind != .symlink && status.groupOrOtherCanWrite {
                problems.append("\(path) has mode \(String(status.mode, radix: 8)): group or other can write")
            }
        }
        return problems
    }

    /// Row 2: the app bundle's static code, nested code included, meets the app requirement of 5.3.
    public static func codeSignature(_ placement: InstallPlacement, layout: InstallLayout,
                                     validator: any CodeValidating = SecurityCodeValidator()) -> RuntimeCheck {
        let id = CheckID.codeSignature
        guard let app = placement.app else {
            if layout.flavor == .debug {
                return RuntimeCheck(id: id, outcome: .warn, detail: "skipped: not in an app bundle (Debug build)")
            }
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "no app bundle to check", fix: reinstallFix(layout))
        }
        let requirement = layout.identity.requirement(for: [layout.identity.app])
        switch validator.checkBundle(at: app, requirement: requirement) {
        case .valid:
            return RuntimeCheck(id: id, outcome: .pass, detail: "\(app) and its nested code meet the \(layout.flavor.rawValue) requirement")
        case .invalid(let reason):
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "\(app): \(reason)", fix: reinstallFix(layout))
        }
    }

    /// Row 3: the running daemon's own dynamic code check.
    public static func ownCode(_ placement: InstallPlacement, layout: InstallLayout,
                               validator: any CodeValidating = SecurityCodeValidator()) -> RuntimeCheck {
        let id = CheckID.daemonSignature
        if placement.app == nil && layout.flavor == .debug {
            return RuntimeCheck(id: id, outcome: .warn, detail: "skipped: not in an app bundle (Debug build)")
        }
        switch validator.checkSelf(requirement: layout.identity.requirement(for: [layout.identity.daemon])) {
        case .valid:
            return RuntimeCheck(id: id, outcome: .pass, detail: "the running daemon meets the daemon requirement")
        case .invalid(let reason):
            return RuntimeCheck(id: id, outcome: .exit, detail: reason, fix: reinstallFix(layout))
        }
    }

    /// Row 4, the part without the store: the app bundle's `ShisaSecurityEpoch` equals the daemon's (`built`).
    public static func bundleEpoch(_ bundle: Int?, built: Int, placement: InstallPlacement, layout: InstallLayout) -> RuntimeCheck {
        let id = CheckID.securityEpoch
        guard let bundle else {
            if placement.app == nil && layout.flavor == .debug {
                return RuntimeCheck(id: id, outcome: .pass, detail: "\(built) (no Info.plist: Debug build outside a bundle)")
            }
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "the bundle has no ShisaSecurityEpoch", fix: reinstallFix(layout))
        }
        guard bundle == built else {
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "the app's Info.plist says \(bundle), the daemon is for \(built)",
                                fix: reinstallFix(layout))
        }
        return RuntimeCheck(id: id, outcome: .pass, detail: "\(bundle)")
    }

    /// Row 4, the daemon's own `Info.plist`: `ShisaPreviousSecurityEpoch` is empty or one less than `ShisaSecurityEpoch`.
    public static func epochSettings(_ parsed: SecurityEpochs.Parsed, layout: InstallLayout) -> RuntimeCheck {
        let id = CheckID.securityEpoch
        switch parsed {
        case .valid(let epochs):
            return RuntimeCheck(id: id, outcome: .pass, detail: "this build: \(epochs)")
        case .missing:
            return RuntimeCheck(id: id, outcome: .pass, detail: "this build: \(BuildIdentity.builtSecurityEpoch) (built in)")
        case .invalid(let reason):
            return RuntimeCheck(id: id, outcome: .doNotMount, detail: "the daemon's Info.plist is wrong: \(reason)",
                                fix: reinstallFix(layout))
        }
    }

    /// Row 4: the bundle's epoch equals the store's. One more runs the epoch change of 7.4 when this build carries the
    /// store's epoch as its previous one. A store with a higher epoch is never opened (no rollback, 14.2 T4).
    public static func storeEpoch(bundle: Int, store: Int) -> RuntimeCheck {
        storeEpoch(SecurityEpochs(current: bundle), store: store)
    }

    public static func storeEpoch(_ epochs: SecurityEpochs, store: Int) -> RuntimeCheck {
        let id = CheckID.vaultEpoch
        let bundle = epochs.current
        if bundle == store { return RuntimeCheck(id: id, outcome: .pass, detail: "\(bundle), the same as the vault") }
        if bundle == store + 1 {
            if epochs.previous == store {
                return RuntimeCheck(id: id, outcome: .pass,
                                    detail: "the vault is at epoch \(store); this build moves it to \(bundle) (7.4)")
            }
            return RuntimeCheck(id: id, outcome: .doNotMount,
                                detail: "the vault is at epoch \(store) and this build at \(bundle); this build cannot change the epoch (7.4)",
                                fix: "Install the Shisa release that changes the epoch from \(store) to \(bundle) (it carries both), "
                                    + "or the build of epoch \(store)")
        }
        if store > bundle {
            return RuntimeCheck(id: id, outcome: .doNotMount,
                                detail: "the vault is at epoch \(store), newer than this build (\(bundle)); "
                                    + "an older build never opens a newer vault (7.4, no rollback)",
                                fix: "This build is older than the vault; install the current Shisa pkg (epoch \(store) or later)")
        }
        return RuntimeCheck(id: id, outcome: .doNotMount,
                            detail: "the vault is at epoch \(store) and this build at \(bundle); a build moves a vault by one epoch only",
                            fix: "Install the Shisa release that moves the vault from epoch \(store) to \(store + 1) and start it once, "
                                + "then each later epoch change in order, then this build")
    }

    package static let keychainAccessDenied = RuntimeCheck(
        id: .integrity, outcome: .doNotMount, detail: "Shisa does not have permission to access the vault Keychain group.",
        fix: "Install the signed Shisa package again. Keep the vault and Keychain items."
    )

    package static let enclaveUnavailable = RuntimeCheck(
        id: .integrity, outcome: .doNotMount, detail: "The Secure Enclave is unavailable.",
        fix: "Unlock and restart the Mac that holds the vault keys. Keep the vault and Keychain items."
    )

    package static let keychainUnavailable = RuntimeCheck(
        id: .integrity, outcome: .doNotMount, detail: "Shisa could not complete a Keychain operation.",
        fix: "Unlock the Mac and restart Shisa. Keep the existing vault and Keychain items."
    )

    package static let integrityKeyUnavailable = RuntimeCheck(
        id: .integrity, outcome: .doNotMount, detail: "The Secure Enclave could not process the integrity key.",
        fix: "Unlock the Mac and restart Shisa. Keep the existing vault and Keychain items."
    )

    /// Row 5: the keychain items exist and the MACs of the `meta` and `keys` rows are correct, from the daemon's
    /// attempt to open the vault. `nil` means the open worked.
    public static func secrets(failure: String?) -> RuntimeCheck {
        let id = CheckID.integrity
        guard let failure else {
            return RuntimeCheck(id: id, outcome: .pass, detail: "keychain items present, meta and keys rows have correct MACs")
        }
        return RuntimeCheck(id: id, outcome: .doNotMount, detail: failure,
                            fix: "Do not use this vault until you know why. Recover the files with `shisa recover --key <recovery key>`, then make a new vault")
    }

    /// Row 6: the agent is registered, and no Phase 1 plist with our label is in `~/Library/LaunchAgents`.
    public static func agent(status: String?, oldPlist: URL, oldPlistExists: Bool, layout: InstallLayout) -> RuntimeCheck {
        let id = CheckID.backgroundItem
        if oldPlistExists {
            return RuntimeCheck(id: id, outcome: .warn, detail: "an old LaunchAgent plist is at \(oldPlist.path(percentEncoded: false))",
                                fix: "Run `launchctl bootout gui/\(getuid())/\(layout.agentLabel)` if it is loaded, then `" + ShellText.command("rm", [oldPlist.path(percentEncoded: false)]) + "`")
        }
        guard let status else { return RuntimeCheck(id: id, outcome: .pass, detail: "not checked here") }
        guard status == "enabled" else {
            return RuntimeCheck(id: id, outcome: .warn, detail: "SMAppService status is \(status)",
                                fix: status == "requiresApproval"
                                    ? "Allow Shisa in System Settings > General > Login Items & Extensions"
                                    : "Run `\(ShellText.quoted(layout.appExecutable)) --register`", requiresLoginItemApproval: status == "requiresApproval")
        }
        return RuntimeCheck(id: id, outcome: .pass, detail: "SMAppService status is enabled")
    }

    /// Row 8: no macFUSE, `libfuse3` or old `/usr/local/libexec/shisad`.
    public static func phase1Leftovers(_ found: [String], files: any FileStatusProvider = FileStatusReader()) -> RuntimeCheck {
        let id = CheckID.oldFiles
        guard !found.isEmpty else { return RuntimeCheck(id: id, outcome: .pass, detail: "none") }
        return RuntimeCheck(id: id, outcome: .warn,
                            detail: "Shisa does not use these any more: \(found.map(ShellText.printable).joined(separator: ", "))",
                            fix: Phase1Leftovers.removalSteps(found, libraryFolderStatus: files.status(Phase1Leftovers.libraryFolder)))
    }
}
