import Foundation
import ShisaClient
import ShisaCore

/// The parts of the status window.
public enum WindowPart: String, CaseIterable, Identifiable, Sendable {
    case overview
    case files
    case groups
    case activity
    case settings
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overview: "Overview"
        case .files: "Files"
        case .groups: "Groups"
        case .activity: "Activity"
        case .settings: "Settings"
        case .about: "About"
        }
    }

    public var symbol: String {
        switch self {
        case .overview: "shield"
        case .files: "lock.doc"
        case .groups: "square.stack.3d.up"
        case .activity: "list.bullet.rectangle"
        case .settings: "gearshape"
        case .about: "info.circle"
        }
    }
}

/// The targets that came before this copy of the app runs, in the order in which the app opens them.
public struct OpenTargetQueue: Equatable, Sendable {
    public private(set) var targets: [OpenTarget] = []

    public init() {}

    public mutating func add(_ target: OpenTarget) {
        if !targets.contains(target) { targets.append(target) }
    }

    /// The target that this copy was started for comes before the clicks that arrived since then.
    public mutating func addFirst(_ target: OpenTarget) {
        if !targets.contains(target) { targets.insert(target, at: 0) }
    }

    public mutating func takeAll() -> [OpenTarget] {
        defer { targets = [] }
        return targets
    }
}

/// What one copy of the app asks the running copy to do, and what a click on a notification does. It can only open a
/// window or a page of System Settings, or look for an update, so it is safe from any sender.
public enum OpenTarget: Equatable, Sendable {
    /// The daemon's empty message: launchd started the app, and the subscription brings the event.
    case wake
    case window(WindowPart, check: String? = nil)
    case setup
    case settings(SettingsPane)
    case checkForUpdates

    private enum Field {
        static let open = "open"
        static let part = "part"
        static let check = "check"
        static let pane = "pane"
    }

    /// The target as the fields of an XPC message or of a notification.
    public var fields: [String: String] {
        switch self {
        case .wake: [:]
        case .window(let part, let check):
            [Field.open: "window", Field.part: part.rawValue].merging(check.map { [Field.check: $0] } ?? [:]) { first, _ in first }
        case .setup: [Field.open: "setup"]
        case .settings(let pane): [Field.open: "settings", Field.pane: pane.rawValue]
        case .checkForUpdates: [Field.open: "updates"]
        }
    }

    /// Nil when the fields name nothing that this version can open.
    public init?(fields: [String: String]) {
        switch fields[Field.open] {
        case nil:
            guard fields.isEmpty else { return nil }
            self = .wake
        case "window":
            guard let part = fields[Field.part].flatMap(WindowPart.init) else { return nil }
            self = .window(part, check: fields[Field.check])
        case "setup": self = .setup
        case "settings":
            guard let pane = fields[Field.pane].flatMap(SettingsPane.init(rawValue:)) else { return nil }
            self = .settings(pane)
        case "updates": self = .checkForUpdates
        default: return nil
        }
    }

    /// What the arguments of the app open. An unknown part opens the overview.
    public init?(_ arguments: AppArguments) {
        switch arguments {
        case .menuBar: self = .wake
        case .window(let part): self = .window(part.flatMap(WindowPart.init) ?? .overview)
        case .setup: self = .setup
        case .checkUpdates: self = .checkForUpdates
        default: return nil
        }
    }
}
