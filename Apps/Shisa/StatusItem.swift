import AppKit
import ShisaAppKit
import ShisaClient

/// The menu bar item (Mac app spec 5.4).
@MainActor
final class StatusItem: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let model: AppModel
    private let perform: (AppAction) -> Void
    private var icon: IconState?
    private let images = MenuBarIcon(template: NSImage(named: "MenuBarTemplate") ?? NSImage(), color: NSImage(named: "MenuBarColor") ?? NSImage())

    init(model: AppModel, perform: @escaping (AppAction) -> Void) {
        self.model = model
        self.perform = perform
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
    }

    func show(_ state: IconState) {
        guard icon != state else { return }
        icon = state
        item.button?.image = images.image(state)
        item.button?.setAccessibilityLabel(state.accessibilityLabel)
        item.button?.toolTip = state.accessibilityLabel
    }

    func remove() { NSStatusBar.system.removeStatusItem(item) }

    func menuNeedsUpdate(_ menu: NSMenu) {
        model.tick()
        menu.items = MenuContents.entries(model.state).map(menuItem)
        Task { await model.refresh() }
    }

    private func menuItem(_ entry: MenuEntry) -> NSMenuItem {
        switch entry {
        case .separator: return .separator()
        case .text(let text):
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case .command(let command):
            let item = NSMenuItem(title: command.title, action: #selector(choose(_:)), keyEquivalent: command.key)
            item.target = self
            item.isEnabled = command.isEnabled
            item.representedObject = command.action.rawValue
            return item
        }
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let action = (item.representedObject as? String).flatMap(AppAction.init(rawValue:)) { perform(action) }
    }
}
