import ShisaClient

/// One row of the menu in the menu bar.
public enum MenuEntry: Equatable, Sendable {
    case text(String)
    case command(MenuCommand)
    case separator
}

public struct MenuCommand: Equatable, Sendable {
    public var action: AppAction
    public var title: String
    public var key: String
    public var isEnabled: Bool

    public init(_ action: AppAction, _ title: String, key: String = "", isEnabled: Bool = true) {
        self.action = action
        self.title = title
        self.key = key
        self.isEnabled = isEnabled
    }
}

public enum MenuContents {
    static let approvalLimit = 10

    public static func entries(_ state: AppState) -> [MenuEntry] {
        var entries: [MenuEntry] = [.text(state.line)]
        let approvals = state.approvals
        entries += approvals.prefix(approvalLimit).map { .text("\($0.name), until \(ClockText.time($0.until))") }
        if approvals.count > approvalLimit { entries.append(.text("and \(approvals.count - approvalLimit) more")) }
        entries += [.command(MenuCommand(.lockNow, "Lock Now", isEnabled: state.isOpen)), .separator]
        entries.append(.command(MenuCommand(.openWindow, "Open Shisa…", key: "o")))
        if !state.setupFinished { entries.append(.command(MenuCommand(.finishSetup, "Finish Setup…"))) }
        entries += [
            .command(MenuCommand(.checkForUpdates, "Check for Updates…")), .separator,
            .command(MenuCommand(.quit, "Quit Shisa", key: "q")),
        ]
        return entries
    }
}
