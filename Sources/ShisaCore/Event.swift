import Foundation

/// Something that happened in the daemon (contract spec 5). The daemon decides the words; a presenter shows them.
public struct Event: Codable, Equatable, Sendable, Identifiable {
    public static let maximumID = 9_007_199_254_740_991

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case approvedForRetry = "approved_for_retry"
        case linksSettled = "links_settled"
        case folderProtected = "folder_protected"
        case folderSkipped = "folder_skipped"
        case folderFilesNotProtected = "folder_files_not_protected"
        case epochChange = "epoch_change"
        case fileSystemOff = "file_system_off"
        case fileSystemOn = "file_system_on"
        case checkFailed = "check_failed"
        case grantStarted = "grant_started"
        case grantEnded = "grant_ended"
        case vaultOpened = "vault_opened"
        case vaultClosed = "vault_closed"

        public var level: Level {
            switch self {
            case .approvedForRetry, .linksSettled, .folderProtected, .folderSkipped, .folderFilesNotProtected, .epochChange, .fileSystemOff,
                 .checkFailed: .attention
            case .grantStarted, .grantEnded, .vaultOpened, .vaultClosed, .fileSystemOn: .state
            }
        }

        /// A kind that must never be silent: it reaches the user also when the app cannot show it (Mac app spec 4).
        public var isSecurityProblem: Bool {
            switch self {
            case .checkFailed, .fileSystemOff, .epochChange: true
            default: false
            }
        }
    }

    public enum Level: String, Codable, Sendable {
        /// For the user to see.
        case attention
        /// Only keeps a display up to date. No presenter gets it.
        case state
    }

    public enum Presentation: String, Codable, Sendable {
        case now
        /// Show it when the user is back at the device.
        case atUnlock = "at_unlock"
    }

    /// What an action on the event needs. Each kind sets only its own fields.
    public struct ActionData: Codable, Equatable, Sendable {
        /// Paths in `~` form.
        public var files: [String]
        public var folder: String?
        /// When the grants end, at the latest.
        public var until: Date?
        /// For `grant_started`, `grant_ended`, `vault_opened` and `vault_closed`.
        public var reason: String?
        public var check: CheckReference?
        public var fromEpoch: Int?
        public var toEpoch: Int?

        public init(files: [String] = [], folder: String? = nil, until: Date? = nil, reason: String? = nil, check: CheckReference? = nil,
                    fromEpoch: Int? = nil, toEpoch: Int? = nil) {
            self.files = files
            self.folder = folder
            self.until = until
            self.reason = reason
            self.check = check
            self.fromEpoch = fromEpoch
            self.toEpoch = toEpoch
        }

        fileprivate func isValid(for kind: Kind) -> Bool {
            switch kind {
            case .approvedForRetry, .linksSettled:
                self == Self(files: files)
            case .folderProtected, .folderFilesNotProtected:
                folder != nil && self == Self(files: files, folder: folder)
            case .folderSkipped:
                folder != nil && reason.flatMap(FolderSkip.Reason.init(rawValue:)) != nil
                    && self == Self(files: files, folder: folder, reason: reason)
            case .epochChange:
                toEpoch != nil && self == Self(fromEpoch: fromEpoch, toEpoch: toEpoch)
            case .fileSystemOff:
                self == Self(check: CheckReference(.fileSystemOff))
            case .fileSystemOn:
                self == Self()
            case .checkFailed:
                check != nil && self == Self(check: check)
            case .grantStarted:
                until != nil && reason.flatMap(GrantSource.init(rawValue:)) != nil
                    && self == Self(files: files, until: until, reason: reason)
            case .grantEnded:
                reason.flatMap(GrantEndReason.init(rawValue:)) != nil && self == Self(files: files, reason: reason)
            case .vaultOpened:
                reason.flatMap(VaultOpenReason.init(rawValue:)) != nil && self == Self(reason: reason)
            case .vaultClosed:
                reason.flatMap(VaultCloseReason.init(rawValue:)).map { ($0 == .checkFailed) == (check != nil) } == true
                    && self == Self(reason: reason, check: check)
            }
        }

        enum CodingKeys: String, CodingKey {
            case files, folder, until, reason, check
            case fromEpoch = "from_epoch"
            case toEpoch = "to_epoch"
        }
    }

    /// Only goes up, also after the daemon starts again.
    public let id: Int
    public let time: Date
    public let kind: Kind
    public let level: Level
    public let present: Presentation
    public let title: String
    public let detail: String
    public let data: ActionData

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        time = try c.decode(Date.self, forKey: .time)
        kind = try c.decode(Kind.self, forKey: .kind)
        level = try c.decode(Level.self, forKey: .level)
        present = try c.decode(Presentation.self, forKey: .present)
        title = try c.decode(String.self, forKey: .title)
        detail = try c.decode(String.self, forKey: .detail)
        data = try c.decode(ActionData.self, forKey: .data)
        guard (1...Self.maximumID).contains(id), level == kind.level else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "invalid event ID or level")
        }
        guard data.isValid(for: kind) else {
            throw DecodingError.dataCorruptedError(forKey: .data, in: c, debugDescription: "invalid data for event kind")
        }
    }

    /// The time has whole seconds, as in JSON, so each subscriber gets an equal event.
    public init(id: Int, time: Date, _ draft: EventDraft) {
        self.id = id
        self.time = Date(timeIntervalSince1970: time.timeIntervalSince1970.rounded(.down))
        kind = draft.kind
        level = draft.kind.level
        present = draft.present
        title = draft.title
        detail = draft.detail
        data = draft.data
    }
}

/// An event before the daemon gives it an id and a time.
public struct EventDraft: Equatable, Sendable {
    public var kind: Event.Kind
    public var present: Event.Presentation
    public var title: String
    public var detail: String
    public var data: Event.ActionData

    public init(_ kind: Event.Kind, title: String, detail: String, data: Event.ActionData = Event.ActionData(), present: Event.Presentation = .now) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.data = data
        self.present = present
    }
}

/// Takes the events of the daemon's parts. `report` must return at once: the gate, the mount and file system calls use it.
public protocol EventReporter: Sendable {
    func report(_ draft: EventDraft)
}

extension EventReporter {
    /// One `grant_started` event for the grants of one approval.
    public func report(started grants: [GrantInfo], path: (String) -> String?) {
        guard let first = grants.first else { return }
        report(.grantStarted(grants.map { path($0.fileID) ?? $0.fileID }, until: first.until, source: first.source))
    }

    /// One `grant_ended` event for each reason.
    public func report(ended grants: [EndedGrant], path: (String) -> String?) {
        var paths: [(reason: GrantEndReason, files: [String])] = []
        for grant in grants {
            let file = path(grant.fileID) ?? grant.fileID
            if let known = paths.firstIndex(where: { $0.reason == grant.reason }) {
                paths[known].files.append(file)
            } else {
                paths.append((grant.reason, [file]))
            }
        }
        for (reason, files) in paths { report(.grantEnded(files, reason: reason)) }
    }
}

public enum VaultOpenReason: String, Sendable {
    case start
    case created
    case replaced
}

public enum VaultCloseReason: String, Sendable {
    case noVault = "no_vault"
    case checkFailed = "check_failed"
    case locked
    case replaced
    case daemonStop = "daemon_stop"
}

extension EventDraft {
    public static func approvedForRetry(_ file: FileRef, windowSeconds: Int) -> EventDraft {
        EventDraft(.approvedForRetry, title: file.path, detail: PromptText.retryNotice(windowSeconds: windowSeconds), data: .init(files: [file.path]))
    }

    public static func linksSettled(_ notice: LinkNotice) -> EventDraft {
        EventDraft(.linksSettled, title: notice.subtitle, detail: notice.message, data: .init(files: notice.files))
    }

    public static func folderProtected(path: String) -> EventDraft {
        EventDraft(.folderProtected, title: path, detail: FolderNotice.protected(path), data: .init(files: [path], folder: FolderRules.parent(of: path)))
    }

    public static func folderSkipped(_ skip: FolderSkip) -> EventDraft {
        EventDraft(.folderSkipped, title: skip.path, detail: FolderNotice.skipped(skip),
                   data: .init(files: [skip.path], folder: FolderRules.parent(of: skip.path), reason: skip.reason.rawValue))
    }

    public static func folderFilesNotProtected(_ paths: [String], in folder: String) -> EventDraft {
        EventDraft(.folderFilesNotProtected, title: folder, detail: FolderNotice.notProtected(paths, in: folder), data: .init(files: paths, folder: folder))
    }

    public static func epochChange(_ message: String, from: Int?, to: Int) -> EventDraft {
        EventDraft(.epochChange, title: "security update", detail: message, data: .init(fromEpoch: from, toEpoch: to))
    }

    public static func fileSystemOff(mounted: Bool = false) -> EventDraft {
        EventDraft(.fileSystemOff, title: "File access is off",
                   detail: mounted ? "Protected files remain available until the volume is unmounted." : "Protected files cannot open.",
                   data: .init(check: CheckReference(.fileSystemOff)))
    }

    public static func fileSystemOn() -> EventDraft {
        EventDraft(.fileSystemOn, title: "File access is on", detail: "The vault can mount again.")
    }

    public static func checkFailed(_ check: RuntimeCheck) -> EventDraft {
        EventDraft(.checkFailed, title: check.name, detail: check.result.detail, data: .init(check: check.result.reference))
    }

    public static func grantStarted(_ paths: [String], until: Date, source: GrantSource) -> EventDraft {
        EventDraft(.grantStarted, title: fileTitle(paths), detail: "Programs can read \(paths.count == 1 ? "it" : "them") without a new approval.",
                   data: .init(files: paths, until: until, reason: source.rawValue))
    }

    public static func grantEnded(_ paths: [String], reason: GrantEndReason) -> EventDraft {
        EventDraft(.grantEnded, title: fileTitle(paths), detail: "The approval ended (\(reason.rawValue)).", data: .init(files: paths, reason: reason.rawValue))
    }

    public static func vaultOpened(_ reason: VaultOpenReason) -> EventDraft {
        EventDraft(.vaultOpened, title: "vault open", detail: "The daemon opened the vault (\(reason.rawValue)).", data: .init(reason: reason.rawValue))
    }

    public static func vaultClosed(_ reason: VaultCloseReason, check: RuntimeCheck? = nil) -> EventDraft {
        EventDraft(.vaultClosed, title: "vault closed", detail: "The vault is not open (\(reason.rawValue)).",
                   data: .init(reason: reason.rawValue, check: check?.result.reference))
    }

    private static func fileTitle(_ paths: [String]) -> String {
        paths.count == 1 ? paths[0] : "\(paths.count) files"
    }
}
