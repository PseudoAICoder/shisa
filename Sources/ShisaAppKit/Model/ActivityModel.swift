import Foundation
import Observation
import ShisaClient
import ShisaCore

/// One row of the Activity part.
public struct ActivityRow: Equatable, Identifiable, Sendable {
    public let id: Int
    public let entry: AuditEntry

    public var event: String {
        guard let name = entry.event else { return "Unreadable line" }
        let words = name.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    var symbol: String? {
        guard let event = entry.event.flatMap(AuditEvent.init(rawValue:)) else { return nil }
        return switch event {
        case .prompt: "touchid"
        case .approved, .denied: nil
        case .timeout, .updateHoldTimeout: "clock.badge.exclamationmark"
        case .cooloffReject: "hand.raised"
        case .openServed: "doc.text"
        case .grantEnd, .leaseEnd, .lock: "lock"
        case .leaseStart, .unprotect: "lock.open"
        case .protect: "lock.shield"
        case .update: "arrow.triangle.2.circlepath"
        case .delete, .groupDelete: "trash"
        case .undelete: "arrow.uturn.backward"
        case .purge: "trash.fill"
        case .linkReplaced: "arrow.triangle.swap"
        case .linkMoved: "arrow.right"
        case .linkMissing: "questionmark.circle"
        case .linkWrongTarget: "signpost.right"
        case .linkReimportFailed: "exclamationmark.triangle"
        case .integrityFailure: "exclamationmark.shield"
        case .foreignUIDReject: "person.crop.circle.badge.xmark"
        case .daemonStart: "play.circle"
        case .daemonStop: "stop.circle"
        case .close: "xmark.circle"
        case .volumeMount: "externaldrive.badge.plus"
        case .volumeLost: "eject"
        case .moduleOff, .moduleTurnedOff: "power"
        case .moduleWrongCopy, .mountFailed: "exclamationmark.triangle"
        case .updateHoldWait: "hourglass"
        case .moduleTurnedOn: "power.circle"
        case .runtimeCheck: "checklist"
        case .epochChange: "key.horizontal"
        case .folderWatch: "folder.badge.plus"
        case .folderUnwatch: "folder.badge.minus"
        case .folderSkip: "folder.badge.questionmark"
        case .groupAdd: "person.badge.plus"
        case .groupRemove: "person.badge.minus"
        case .groupSet: "slider.horizontal.3"
        case .backupEnabled, .backupConfigured, .backupDisabled: "gearshape"
        case .backupSaved, .backupSkipped: "clock.arrow.circlepath"
        case .backupRemoved: "trash"
        case .backupFailed: "exclamationmark.triangle"
        case .initialize: "lock.shield.fill"
        }
    }
}

/// `shisa log` for the Activity part: the latest entries, the newest first.
@MainActor
@Observable
public final class ActivityModel {
    public static let limit = 500
    /// `load` starts to follow the log before it reads it, so the newest lines can come twice.
    static let overlap = 50

    public private(set) var rows: [ActivityRow] = []
    public private(set) var isLoading = false
    public var search = ""
    public var result: AuditResult?

    @ObservationIgnored private let client: VaultClient
    @ObservationIgnored private let state: () -> AppState
    @ObservationIgnored private var follower: AuditFollower?
    @ObservationIgnored private var nextID = 0

    public init(client: VaultClient, state: @escaping () -> AppState = { AppState() }) {
        self.client = client
        self.state = state
    }

    var filter: AuditFilter {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return AuditFilter(result: result) }
        let state = state()
        let filePaths = state.items.lazy.filter { item in
            item.entry.file.groups.contains { $0.localizedCaseInsensitiveContains(query) }
        }.flatMap { $0.entry.links.map(\.path) + [$0.entry.displayPath] }
        let folderPaths = state.folders.lazy.filter { folder in
            folder.groups.contains { $0.localizedCaseInsensitiveContains(query) }
        }.map(\.path)
        let paths = Set(filePaths).union(folderPaths)
        let normalizedQuery = query.hasPrefix("/") ? client.paths.tildePath(client.url(query)) : query
        return AuditFilter(result: result, search: normalizedQuery, groupPaths: paths)
    }

    public func load() async {
        isLoading = true
        let client = client, filter = filter, count = Self.limit
        let (entries, follower) = await OffMain.value {
            let follower = client.followLog(filter: filter)
            return (client.log(count: count, filter: filter), follower)
        }
        guard !Task.isCancelled, filter == self.filter else { return }
        self.follower = follower
        rows = []
        add(entries)
        isLoading = false
    }

    /// Adds the lines that the daemon wrote since the last call.
    public func follow() async {
        guard let current = follower else { return }
        let filter = filter
        let (entries, next) = await OffMain.value {
            var follower = current
            return (follower.next(), follower)
        }
        guard !Task.isCancelled, filter == self.filter, follower != nil else { return }
        follower = next
        let shown = Set(rows.prefix(Self.overlap).map(\.entry.raw))
        add(entries.filter { !shown.contains($0.raw) })
    }

    private func add(_ entries: [AuditEntry]) {
        guard !entries.isEmpty else { return }
        let added = entries.map { entry in
            defer { nextID += 1 }
            return ActivityRow(id: nextID, entry: entry)
        }
        rows = Array((added.reversed() + rows).prefix(Self.limit))
    }
}
