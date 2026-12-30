import AppKit
import SwiftUI

package struct SettingsDial: NSViewRepresentable {
    package enum Unit {
        case seconds, hours, backups

        package func description(_ value: Int) -> String {
            let name = switch self {
            case .seconds: value == 1 ? "second" : "seconds"
            case .hours: value == 1 ? "hour" : "hours"
            case .backups: value == 1 ? "backup" : "backups"
            }
            return "\(value.formatted()) \(name)"
        }
    }

    let title: String
    let unit: Unit
    let value: Int
    let defaultValue: Int
    let savedValue: Int?
    let maximum: Int
    let group: SettingsDialGroup
    let change: (Int) -> Void
    @Environment(\.isEnabled) private var enabled

    package init(title: String, unit: Unit, value: Int, defaultValue: Int, savedValue: Int?,
                 maximum: Int, group: SettingsDialGroup, change: @escaping (Int) -> Void) {
        self.title = title
        self.unit = unit
        self.value = value
        self.defaultValue = defaultValue
        self.savedValue = savedValue
        self.maximum = maximum
        self.group = group
        self.change = change
    }

    package func makeNSView(context: Context) -> DialView {
        DialView()
    }

    package func updateNSView(_ view: DialView, context: Context) {
        view.configure(title: title, unit: unit, value: value, defaultValue: defaultValue, savedValue: savedValue,
                       maximum: maximum, revision: group.revision, animateRestore: group.animateRestore,
                       enabled: enabled, begin: group.stop, change: change)
    }

    package static func dismantleNSView(_ view: DialView, coordinator: ()) {
        view.stop()
    }

    package final class DialView: NSView {
        private var motion = SettingsDialMotion()
        private var value = 1
        private var unit: Unit = .seconds
        private var defaultValue = 1
        private var savedValue: Int?
        private var maximum = 1
        private var revision: UInt = 0
        private var enabled = false
        private var dragging = false
        private var pointerDisassociated = false
        private var trackingScroll = false
        private var animationTimer: Timer?
        private var scrollEnd: Timer?
        private var settling: DialSettle?
        private var visualOffset = 0.0
        private var offset: Double { settling == nil ? motion.remainder : visualOffset }
        private var lastFrame: TimeInterval = 0
        private var begin: () -> UInt = { 0 }
        private var change: (Int) -> Void = { _ in }

        package override var acceptsFirstResponder: Bool { enabled }
        package override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 2) }

        func configure(title: String, unit: Unit, value: Int, defaultValue: Int, savedValue: Int?,
                       maximum: Int, revision: UInt, animateRestore: Bool, enabled: Bool,
                       begin: @escaping () -> UInt, change: @escaping (Int) -> Void) {
            let restoring = animateRestore && revision != self.revision && value != self.value && self.enabled && enabled
            let displayed = Double(self.value) + offset
            if revision != self.revision || value != self.value || !enabled { stop() }
            let cursorChanged = self.enabled != enabled
            self.revision = revision
            self.value = value
            self.unit = unit
            self.defaultValue = defaultValue
            self.savedValue = savedValue
            self.maximum = maximum
            self.enabled = enabled
            self.begin = begin
            self.change = change
            if cursorChanged { window?.invalidateCursorRects(for: self) }

            setAccessibilityElement(true)
            setAccessibilityRole(.slider)
            setAccessibilityLabel(title + " dial")
            let defaultHelp = "Default \(unit.description(defaultValue))."
            let savedHelp = savedValue.map { " Saved value \(unit.description($0))." } ?? ""
            setAccessibilityHelp(defaultHelp + savedHelp)
            setAccessibilityValue(value)
            setAccessibilityValueDescription(unit.description(value))
            setAccessibilityMinValue(1)
            setAccessibilityMaxValue(maximum)
            setAccessibilityEnabled(enabled)
            if restoring { settle(.restoring(from: displayed, to: value)) }
            needsDisplay = true
        }

        package override func resetCursorRects() {
            if enabled { addCursorRect(bounds, cursor: .openHand) }
        }

        package override func viewWillMove(toWindow newWindow: NSWindow?) {
            stop()
            NotificationCenter.default.removeObserver(self)
            if let newWindow {
                for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
                                                           name: name, object: newWindow)
                }
                NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
                                                       name: NSApplication.didResignActiveNotification, object: nil)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        package override func viewDidHide() {
            stop()
            super.viewDidHide()
        }

        package override func mouseDown(with event: NSEvent) {
            guard enabled else { return }
            startInput()
            window?.makeFirstResponder(self)
            dragging = true
            if CGAssociateMouseAndMouseCursorPosition(0) == .success {
                pointerDisassociated = true
                NSCursor.hide()
            }
        }

        package override func mouseDragged(with event: NSEvent) {
            guard dragging else { return }
            let next = motion.drag(event.deltaX, at: event.timestamp, seconds: value, maximum: maximum)
            update(next)
        }

        package override func mouseUp(with event: NSEvent) {
            guard dragging else { return }
            restorePointer()
            motion.release(at: event.timestamp)
            if motion.isCoasting { animate() } else { settle() }
        }

        private func animate() {
            lastFrame = ProcessInfo.processInfo.systemUptime
            guard animationTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
                guard let self else {
                    timer.invalidate()
                    return
                }
                MainActor.assumeIsolated { self.advanceAnimation() }
            }
            animationTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func settle() {
            settle(DialSettle(displacement: motion.remainder, velocity: motion.springVelocity))
        }

        private func settle(_ spring: DialSettle) {
            scrollEnd?.invalidate()
            scrollEnd = nil
            trackingScroll = false
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  abs(spring.displacement) > 0.001 || abs(spring.velocity) > 0.01 else {
                stop()
                return
            }
            visualOffset = spring.displacement
            settling = spring
            animate()
        }

        package override func scrollWheel(with event: NSEvent) {
            let momentum = !event.momentumPhase.isEmpty
            let delta = event.scrollingDeltaX
            let horizontal = delta != 0 && abs(delta) >= abs(event.scrollingDeltaY)
            let phaseOnly = trackingScroll && delta == 0 && event.scrollingDeltaY == 0
            guard enabled, horizontal || phaseOnly else {
                if trackingScroll && !momentum { stop() }
                super.scrollWheel(with: event)
                return
            }
            let pushingPastLimit = (delta > 0 && value == 1) || (delta < 0 && value == maximum)
            if settling != nil && pushingPastLimit && !event.phase.contains(.began) { return }
            if momentum {
                guard trackingScroll else { return }
            } else if !trackingScroll || event.phase.contains(.began) {
                startInput()
                trackingScroll = true
            }

            let next = motion.scroll(-delta, at: event.timestamp, seconds: value, maximum: maximum)
            update(next)
            scrollEnd?.invalidate()
            scrollEnd = nil
            if motion.impactVelocity != nil || event.phase.contains(.cancelled)
                || event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                settle()
            } else if !momentum && (event.phase.isEmpty || event.phase.contains(.ended)) {
                let timer = Timer(timeInterval: 0.08, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.settle() }
                }
                scrollEnd = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }

        package override func keyDown(with event: NSEvent) {
            switch event.specialKey {
            case .leftArrow, .downArrow: adjust(increasing: false)
            case .rightArrow, .upArrow: adjust(increasing: true)
            default:
                if event.charactersIgnoringModifiers == "\u{1b}" { cancelOperation(nil) }
                else { super.keyDown(with: event) }
            }
        }

        package override func cancelOperation(_ sender: Any?) {
            if dragging || animationTimer != nil || trackingScroll { stop() }
            else { super.cancelOperation(sender) }
        }

        package override func accessibilityPerformIncrement() -> Bool {
            adjust(increasing: true)
        }

        package override func accessibilityPerformDecrement() -> Bool {
            adjust(increasing: false)
        }

        package override func drawFocusRingMask() {
            NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill()
        }

        package override func draw(_ dirtyRect: NSRect) {
            let frame = focusRingMaskBounds
            let bezel = NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4)
            let isLight = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
            let gray: CGFloat = isLight ? 0.85 : 0.105
            NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1).setFill()
            bezel.lineWidth = 0.5
            bezel.fill()
            NSGraphicsContext.saveGraphicsState()
            bezel.addClip()

            let radius = frame.width / 2
            let step: CGFloat = 6 / radius
            let extent = Int(ceil(.pi / (2 * step)))
            for delta in -extent...extent {
                let angle = (CGFloat(delta) - offset) * step
                guard abs(angle) < .pi / 2 else { continue }
                let depth = cos(angle)
                let x = frame.midX + radius * sin(angle)
                let tick = value + delta
                let inRange = (1...maximum).contains(tick)
                let opacity = (enabled ? 0.78 : 0.20) * depth * depth * depth
                if !inRange {
                    let diameter = 1.2 + 0.55 * depth
                    NSColor.labelColor.withAlphaComponent((enabled ? 0.50 : 0.20) * depth).setFill()
                    NSBezierPath(ovalIn: NSRect(x: x - diameter / 2, y: frame.midY - diameter / 2,
                                                width: diameter, height: diameter)).fill()
                    continue
                }
                NSColor.labelColor.withAlphaComponent(opacity).setStroke()
                let height = (tick.isMultiple(of: 5) ? 13.0 : 7.0) * (0.45 + 0.55 * depth)
                drawLine(x: x, y: frame.midY - height / 2, height: height, width: 0.5 + 0.6 * depth)
            }

            func marker(_ mark: Int, color: NSColor, y: CGFloat) {
                let angle = (CGFloat(mark - value) - offset) * step
                let position = sin(min(max(angle, -.pi / 2), .pi / 2))
                let inset = min(3, radius)
                let x = frame.midX + min(max(radius * position, inset - radius), radius - inset)
                let opacity = 1 - 0.62 * position * position
                color.withAlphaComponent(enabled ? opacity : opacity * 0.3).setFill()
                NSBezierPath(roundedRect: NSRect(x: x - 1.5, y: y, width: 3, height: 6), xRadius: 1, yRadius: 1).fill()
            }
            marker(defaultValue, color: .systemGreen, y: frame.maxY - 7)
            if let savedValue { marker(savedValue, color: .systemYellow, y: frame.minY + 1) }
            (enabled ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setStroke()
            drawLine(x: frame.midX, y: frame.minY + 7, height: frame.height - 14, width: 2)
            NSGraphicsContext.restoreGraphicsState()
            NSColor.separatorColor.setStroke()
            bezel.stroke()
            if window?.firstResponder === self {
                NSGraphicsContext.saveGraphicsState()
                NSFocusRingPlacement.only.set()
                drawFocusRingMask()
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        private func drawLine(x: CGFloat, y: CGFloat, height: CGFloat, width: CGFloat) {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x, y: y))
            line.line(to: NSPoint(x: x, y: y + height))
            line.lineWidth = width
            line.stroke()
        }

        @discardableResult
        private func adjust(increasing: Bool) -> Bool {
            guard enabled else { return false }
            startInput()
            if increasing && value < maximum { update(value + 1) }
            if !increasing && value > 1 { update(value - 1) }
            return true
        }

        private func startInput() {
            stop()
            revision = begin()
        }

        private func advanceAnimation() {
            let now = ProcessInfo.processInfo.systemUptime
            if let settling {
                let elapsed = now - lastFrame
                visualOffset = settling.offset(at: elapsed)
                needsDisplay = true
                if elapsed >= DialSettle.duration { stop() }
                return
            }
            let next = motion.coast(for: now - lastFrame, seconds: value, maximum: maximum)
            lastFrame = now
            update(next)
            if !motion.isCoasting { settle() }
        }

        private func update(_ value: Int) {
            needsDisplay = true
            guard self.value != value else { return }
            self.value = value
            setAccessibilityValue(value)
            setAccessibilityValueDescription(unit.description(value))
            NSAccessibility.post(element: self, notification: .valueChanged)
            change(value)
        }

        private func restorePointer() {
            dragging = false
            if pointerDisassociated {
                CGAssociateMouseAndMouseCursorPosition(1)
                NSCursor.unhide()
                pointerDisassociated = false
            }
        }

        @objc private func interrupted(_ notification: Notification) { stop() }

        func stop() {
            restorePointer()
            animationTimer?.invalidate()
            animationTimer = nil
            scrollEnd?.invalidate()
            scrollEnd = nil
            settling = nil
            trackingScroll = false
            motion = SettingsDialMotion()
            needsDisplay = true
        }
    }
}
