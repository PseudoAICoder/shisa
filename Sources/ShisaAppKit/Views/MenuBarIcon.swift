import AppKit
import SwiftUI

extension IconState {
    /// The symbol that the Overview part uses.
    public var symbolName: String {
        switch self {
        case .ready, .open: "shield.fill"
        case .problem: "exclamationmark.shield.fill"
        case .setup: "shield"
        }
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .open: .orange
        case .problem: .red
        case .setup: .secondary
        }
    }
}

/// The images of the menu bar item (Mac app spec 5.4).
public struct MenuBarIcon {
    public static let size = NSSize(width: 18, height: 18)
    static let setupOpacity = 0.45
    private static let badge = NSRect(x: 10, y: 0, width: 8, height: 8)

    private let template: NSImage
    private let color: NSImage

    /// `template` is one shape in black, and `color` is the same shape in its colors.
    public init(template: NSImage, color: NSImage) {
        self.template = template
        self.color = color
    }

    public func image(_ state: IconState) -> NSImage {
        let base = state == .open ? color : template
        let image = NSImage(size: Self.size, flipped: false) { bounds in
            base.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: state == .setup ? Self.setupOpacity : 1)
            if state == .problem { Self.drawBadge() }
            return true
        }
        image.isTemplate = state != .open
        image.accessibilityDescription = state.accessibilityLabel
        return image
    }

    private static func drawBadge() {
        func fill(_ path: NSBezierPath, _ operation: NSCompositingOperation) {
            NSGraphicsContext.current?.compositingOperation = operation
            NSColor.black.setFill()
            path.fill()
        }
        fill(NSBezierPath(ovalIn: badge.insetBy(dx: -1, dy: -1)), .clear)
        fill(NSBezierPath(ovalIn: badge), .sourceOver)
        fill(NSBezierPath(rect: NSRect(x: badge.midX - 0.75, y: badge.minY + 3.25, width: 1.5, height: 3.25)), .clear)
        fill(NSBezierPath(rect: NSRect(x: badge.midX - 0.75, y: badge.minY + 1.25, width: 1.5, height: 1.25)), .clear)
    }
}
