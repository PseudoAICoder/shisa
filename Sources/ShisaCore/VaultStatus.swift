import Foundation

/// `vault` checks are part of the contract of each platform; `platform` checks look at the install on this Mac.
public enum CheckGroup: String, CaseIterable, Codable, Sendable {
    case platform
    case vault
}

/// The checks of `shisa doctor`, in the order they show.
public enum CheckID: String, CaseIterable, Codable, Sendable {
    case installLocation = "install_location"
    case installResult = "install_result"
    case codeSignature = "code_signature"
    case securityEpoch = "security_epoch"
    case cliSignature = "cli_signature"
    case daemonSignature = "daemon_signature"
    case commandLink = "command_link"
    case manualLink = "manual_link"
    case agentSkill = "agent_skill"
    case backgroundItem = "background_item"
    case automaticUpdates = "automatic_updates"
    case oldFiles = "old_files"
    case fileSystemModule = "file_system_module"
    case fileSystemOff = "file_system_off"
    case moduleInUse = "module_in_use"
    case syncedLinks = "synced_links"
    case vault
    case fileModes = "file_modes"
    case linkTargets = "link_targets"
    case oldVersions = "old_versions"
    case integrity
    case recoveryKey = "recovery_key"
    case vaultEpoch = "vault_epoch"
    case epochChange = "epoch_change"
    case watchedFolders = "watched_folders"
    case mount
    case daemon

    public var group: CheckGroup {
        switch self {
        case .installLocation, .installResult, .codeSignature, .securityEpoch, .cliSignature, .daemonSignature, .commandLink, .manualLink, .agentSkill,
             .backgroundItem, .automaticUpdates, .oldFiles, .fileSystemModule, .fileSystemOff, .moduleInUse, .syncedLinks: .platform
        case .vault, .fileModes, .linkTargets, .oldVersions, .integrity, .recoveryKey, .vaultEpoch, .epochChange, .watchedFolders, .mount, .daemon: .vault
        }
    }

    public var name: String {
        switch self {
        case .installLocation: "install location"
        case .installResult: "last install"
        case .codeSignature: "code signature"
        case .securityEpoch: "security epoch"
        case .cliSignature: "shisa signature"
        case .daemonSignature: "shisad signature"
        case .commandLink: "command link"
        case .manualLink: "manual link"
        case .agentSkill: "agent skill"
        case .backgroundItem: "background item"
        case .automaticUpdates: "automatic updates"
        case .oldFiles: "old files"
        case .fileSystemModule: "file system module"
        case .fileSystemOff: "file access"
        case .moduleInUse: "module copy in use"
        case .syncedLinks: "links in synced folders"
        case .vault: "vault"
        case .fileModes: "file modes"
        case .linkTargets: "link targets"
        case .oldVersions: "old versions"
        case .integrity: "vault integrity"
        case .recoveryKey: "recovery key"
        case .vaultEpoch: "security epoch of the vault"
        case .epochChange: "security epoch change"
        case .watchedFolders: "watched folders"
        case .mount: "mount"
        case .daemon: "daemon"
        }
    }
}

public struct CheckReference: Codable, Hashable, Sendable {
    public let group: CheckGroup
    public let id: String

    public init(group: CheckGroup, id: String) {
        self.group = group
        self.id = id
    }

    public init(_ check: CheckID) {
        self.init(group: check.group, id: check.rawValue)
    }

    public var knownID: CheckID? {
        guard let check = CheckID(rawValue: id), check.group == group else { return nil }
        return check
    }
}

public struct CheckResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pass, warn, fail
    }

    public let group: CheckGroup
    public let id: String
    public let status: Status
    public let detail: String

    public init(_ reference: CheckReference, status: Status, detail: String) {
        group = reference.group
        id = reference.id
        self.status = status
        self.detail = detail
    }

    public var reference: CheckReference { CheckReference(group: group, id: id) }

    public static func fileSystemOff(mounted: Bool) -> CheckResult {
        mounted ? CheckResult(CheckReference(.fileSystemOff), status: .fail,
                              detail: "File access is off. Protected files still open until the volume is unmounted.")
            : CheckID.fileSystemOff.result(.fail)
    }
}

extension CheckID {
    public func result(_ status: CheckResult.Status) -> CheckResult {
        let detail = switch (self, status) {
        case (.fileSystemOff, .fail): "File access is off. Protected files cannot open."
        case (.moduleInUse, .fail): "The running file system provider failed its identity check."
        case (.moduleInUse, .warn): "The file system provider has not connected yet."
        case (.moduleInUse, .pass): "The daemon accepted the running file system provider."
        case (.integrity, .fail): "Vault integrity check failed."
        case (.epochChange, .fail): "The vault security epoch change did not finish."
        case (.vaultEpoch, .fail): "The vault security epoch is incompatible with this build."
        case (.securityEpoch, .fail): "The installed components have inconsistent version information."
        case (.installLocation, .fail): "The installation location or its permissions are incorrect."
        case (.codeSignature, .fail): "The application signature check failed."
        case (.daemonSignature, .fail): "The daemon signature check failed."
        case (_, .pass): "The \(name) check passed."
        case (_, .warn): "The \(name) check needs attention."
        case (_, .fail): "The \(name) check failed."
        }
        return CheckResult(CheckReference(self), status: status, detail: detail)
    }
}

public struct VaultStatus: Equatable, Sendable {
    public enum State: String, Codable, Sendable, CaseIterable {
        case open, none, closed, locked, starting
    }

    public let state: State
    public let check: CheckResult?

    init(state: State, check: CheckResult? = nil) {
        self.state = state
        self.check = check
    }

    public static let open = VaultStatus(state: .open)
    public static let none = VaultStatus(state: .none)
    public static let locked = VaultStatus(state: .locked)
    public static let starting = VaultStatus(state: .starting)

    public static func closed(_ check: RuntimeCheck) -> VaultStatus {
        VaultStatus(state: .closed, check: check.result)
    }

    public var message: String? {
        switch state {
        case .open: nil
        case .none: "No vault exists. Run `shisa init`."
        case .locked: SecretItemError.lockedRetryAfterUnlock.description
        case .starting: "The daemon is starting. Try again."
        case .closed: check?.detail
        }
    }

    public var refusal: (code: ControlErrorCode, message: String)? {
        guard let message else { return nil }
        return (state == .none ? .notFound : .failure, message)
    }
}
