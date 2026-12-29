import Foundation
import ShisaClient
import ShisaCore

/// Something that the user must fix before protected files work.
public struct Problem: Equatable, Sendable {
    /// A few words, as the menu shows them after "Problem:".
    public var title: String
    public var detail: String
    public var fix: String?
    public var pane: SettingsPane?

    public init(title: String, detail: String, fix: String? = nil, pane: SettingsPane? = nil) {
        self.title = title
        self.detail = detail
        self.fix = fix
        self.pane = pane
    }

    init(_ result: CheckResult, platform: any PlatformChecks = MacPlatformChecks(), nativeCheck: RuntimeCheck? = nil) {
        let check = DoctorCheck(result, platform: platform, nativeCheck: nativeCheck)
        self.init(title: "check failed: \(check.name)", detail: check.detail, fix: check.fix, pane: check.settingsPane)
    }
}

/// A file, or a group that unlocks together, that programs can read now.
public struct LiveApproval: Equatable, Identifiable, Sendable {
    public enum Subject: Equatable, Sendable {
        case file(path: String)
        case group(name: String, files: Int)
    }

    public var id: String
    public var subject: Subject
    public var until: Date

    public var name: String {
        switch subject {
        case .file(let path): path
        case .group(let name, let files): "Group \(GroupName.display(name)) (\(GroupText.fileCount(files)))"
        }
    }
}

/// What the daemon said last, and what the app shows for it.
public struct AppState: Equatable, Sendable {
    /// How long an open vault may stay without its volume before it counts as a problem. After an update the daemon
    /// mounts the vault up to a minute later.
    public static let mountPatience: TimeInterval = 90

    public var report: StatusReport?
    public var items: [ListItem]
    public var folders: [VaultFolder]
    /// The watched folders that are missing on disk.
    public var missingFolders: Set<String>
    /// Why the daemon did not answer, or nil when it did.
    public var unreachable: String?
    /// Why the daemon did not give the list, or nil. `items` and `folders` are then the last ones that it gave.
    public var listFailure: String?
    /// The daemon said that the file system module is off in System Settings.
    public var fileSystemOff: Bool
    /// Since when the vault is open with no volume.
    public var unmountedSince: Date?
    public var setupFinished: Bool
    public var now: Date

    public init(report: StatusReport? = nil, items: [ListItem] = [], folders: [VaultFolder] = [], missingFolders: Set<String> = [],
                unreachable: String? = nil, listFailure: String? = nil, fileSystemOff: Bool = false, unmountedSince: Date? = nil, setupFinished: Bool = false, now: Date = Date()) {
        self.report = report
        self.items = items
        self.folders = folders
        self.missingFolders = missingFolders
        self.unreachable = unreachable
        self.listFailure = listFailure
        self.fileSystemOff = fileSystemOff
        self.unmountedSince = unmountedSince
        self.setupFinished = setupFinished
        self.now = now
    }

    public var groups: [GroupInfo] { report?.groups ?? [] }
    public var isOpen: Bool { report?.vault.state == .open }
    public var isMounted: Bool { report?.mounted == true }
    public var hasVault: Bool { report.map { $0.vault.state != .none } ?? false }
    public var activeItems: [ListItem] { items.filter { $0.entry.file.state == .active } }

    public var problem: Problem? {
        if let unreachable {
            return Problem(title: "the Shisa daemon does not answer", detail: unreachable,
                           fix: "Allow Shisa in System Settings > General > Login Items & Extensions", pane: .loginItems)
        }
        guard let report else { return nil }
        if let check = report.checks.first(where: { $0.status == .fail }) {
            return Problem(check, nativeCheck: report.nativeCheck)
        }
        guard report.vault.state == .open else { return nil }
        if fileSystemOff { return Problem(.fileSystemOff(mounted: report.mounted)) }
        if let listFailure { return Problem(title: "the list of files is not available", detail: "Your files are safe, but Shisa cannot show them now. \(listFailure)") }
        guard !report.mounted else { return nil }
        if let unmountedSince, now.timeIntervalSince(unmountedSince) >= Self.mountPatience {
            return Problem(title: "the vault is not mounted", detail: "Protected files cannot be read until the vault is mounted.",
                           fix: FileSystemModuleState.turnOnAdvice, pane: .fileSystemExtensions)
        }
        return nil
    }

    /// The approvals that are live, the first to end first. The files of a group that unlocks together are one line when
    /// all of them end at the same time.
    public var approvals: [LiveApproval] {
        guard let report else { return [] }
        var ends: [String: Date] = [:]
        for grant in report.grants where grant.until > now { ends[grant.fileID] = max(ends[grant.fileID] ?? .distantPast, grant.until) }
        var result: [LiveApproval] = []
        for group in report.groups where group.unlockTogether {
            let members = activeItems.map(\.entry.file).filter { $0.groups.contains(group.name) }.map(\.id)
            let times = Set(members.map { ends[$0] })
            guard members.count > 1, times.count == 1, let until = times.first ?? nil else { continue }
            result.append(LiveApproval(id: "group:\(group.name)", subject: .group(name: group.name, files: members.count), until: until))
            members.forEach { ends[$0] = nil }
        }
        let names = ListText.names(items)
        result += ends.map { LiveApproval(id: "file:\($0.key)", subject: .file(path: names[$0.key] ?? $0.key), until: $0.value) }
        return result.sorted { ($0.until, $0.name) < ($1.until, $1.name) }
    }

    public var openFileCount: Int {
        Set((report?.grants ?? []).filter { $0.until > now }.map(\.fileID)).count
    }

    public var icon: IconState {
        if problem != nil && (setupFinished || hasVault) { return .problem }
        if !setupFinished { return .setup }
        return openFileCount > 0 ? .open : .ready
    }

    /// One line that says how Shisa is now.
    public var line: String {
        switch icon {
        case .problem: "Problem: \(problem?.title ?? "unknown")"
        case .setup: "The setup is not finished"
        case .open: openLine
        case .ready: readyLine
        }
    }

    private var openLine: String {
        let ends = approvals.map(\.until)
        let count = GroupText.fileCount(openFileCount)
        guard let last = ends.max() else { return "\(count) open" }
        return Set(ends).count == 1 ? "\(count) open until \(ClockText.time(last))" : "\(count) open, the last until \(ClockText.time(last))"
    }

    private var readyLine: String {
        switch report?.vault.state {
        case nil, .starting?: return "Shisa starts…"
        case .locked?: return "The vault opens when you unlock the screen"
        case VaultStatus.State.none?: return "There is no vault"
        case .open?, .closed?:
            guard isMounted else { return "Shisa mounts the vault…" }
            let count = activeItems.count
            return count == 0 ? "No protected files" : "\(GroupText.fileCount(count)) protected, none open"
        }
    }
}

/// The state that the menu bar icon shows.
public enum IconState: String, CaseIterable, Sendable {
    case ready
    case open
    case problem
    case setup

    public var accessibilityLabel: String {
        switch self {
        case .ready: BuildIdentity.productName
        case .open: "Shisa, files are open"
        case .problem: "Shisa, there is a problem"
        case .setup: "Shisa, the setup is not finished"
        }
    }
}

public enum ClockText {
    public static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// The time of a log entry: to the second today, else with the day.
    public static func entry(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .standard)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    public static func moment(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? "today at \(time(date))" : date.formatted(date: .abbreviated, time: .shortened)
    }
}
