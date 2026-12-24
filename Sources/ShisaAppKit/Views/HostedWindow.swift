import AppKit
import SwiftUI

/// A window for one SwiftUI view. SwiftUI ends the tasks of a view only when the view goes away, and AppKit keeps the
/// content of a closed window, so this window removes its content when it closes. Make a new one to show the view again.
public final class HostedWindow: NSWindow {
    public static func make(_ view: some View, title: String, resizable: Bool) -> HostedWindow {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = resizable ? [.minSize] : [.preferredContentSize]
        let window = HostedWindow(contentViewController: controller)
        window.title = title
        window.styleMask = resizable ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        return window
    }

    public override func close() {
        super.close()
        contentViewController = nil
    }
}
