import AppKit
import ShisaCore

/// The menu of the app while a window is open.
@MainActor
enum MainMenu {
    static func make(target: AnyObject, about: Selector, settings: Selector, updates: Selector, guide: Selector) -> NSMenu {
        let name = BuildIdentity.productName
        let menu = NSMenu()
        menu.addItem(submenu(name, [
            item("About \(name)", about, target: target), item("Check for Updates…", updates, target: target), .separator(),
            item("Settings…", settings, ",", target: target), .separator(),
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
        ]))
        menu.addItem(submenu("File", [item("Close Window", #selector(NSWindow.performClose(_:)), "w")]))
        menu.addItem(submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        let windows = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), item("Zoom", #selector(NSWindow.performZoom(_:))), .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        menu.addItem(windows)
        let help = submenu("Help", [item("\(name) User Guide", guide, "?", target: target)])
        menu.addItem(help)
        NSApp.windowsMenu = windows.submenu
        NSApp.helpMenu = help.submenu
        return menu
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = NSMenu(title: title)
        item.submenu?.items = items
        return item
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                             target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }
}
