import Foundation
import Observation

@MainActor
@Observable
package final class SettingsDialGroup {
    package init() {}
    private(set) var revision: UInt = 0
    private(set) var animateRestore = false

    @discardableResult
    package func stop() -> UInt {
        restore(animated: false)
        return revision
    }

    package func restore(animated: Bool = true) {
        revision &+= 1
        animateRestore = animated
    }
}

struct SettingsDialMotion {
    private static let pointsPerSecond = 6.0
    private static let frameInterval = 1.0 / 60
    private static let minimumCoastingSpeed = 48.0
    private static let maximumCoastingSpeed = 25_000.0
    private static let dragReleaseLimit = 0.08
    private static let braking = 7.0

    private(set) var remainder = 0.0
    private(set) var isCoasting = false
    private(set) var velocity = 0.0
    private(set) var impactVelocity: Double?

    var springVelocity: Double {
        impactVelocity ?? min(max(velocity, -18), 18)
    }

    private var lastDragTime: TimeInterval?
    private var lastScrollTime: TimeInterval?

    mutating func drag(_ delta: Double, at time: TimeInterval, seconds: Int, maximum: Int) -> Int {
        let elapsed = Self.elapsed(since: lastDragTime, at: time)
        let movement = Self.movement(-delta, elapsed: elapsed, maximum: maximum)
        let speed = min(max(movement / elapsed, -Self.maximumCoastingSpeed), Self.maximumCoastingSpeed)
        velocity = velocity.sign == speed.sign ? velocity * 0.3 + speed * 0.7 : speed
        lastDragTime = time
        return move(movement, speed: speed, seconds: seconds, maximum: maximum)
    }

    mutating func scroll(_ delta: Double, at time: TimeInterval, seconds: Int, maximum: Int) -> Int {
        let elapsed = Self.elapsed(since: lastScrollTime, at: time)
        lastScrollTime = time
        let movement = Self.movement(delta, elapsed: elapsed, maximum: maximum)
        return move(movement, speed: movement / elapsed, seconds: seconds, maximum: maximum)
    }

    mutating func release(at time: TimeInterval) {
        guard let lastDragTime, time >= lastDragTime, time - lastDragTime < Self.dragReleaseLimit,
              abs(velocity) >= Self.minimumCoastingSpeed else {
            if let lastDragTime, time - lastDragTime >= Self.dragReleaseLimit { velocity = 0 }
            return
        }
        velocity = min(max(velocity, -Self.maximumCoastingSpeed), Self.maximumCoastingSpeed)
        isCoasting = true
    }

    mutating func coast(for elapsed: TimeInterval, seconds: Int, maximum: Int) -> Int {
        guard isCoasting, elapsed.isFinite, elapsed > 0 else { return seconds }
        let decay = exp(-Self.braking * elapsed)
        let movement = velocity * (1 - decay) / Self.braking
        let speed = velocity
        velocity *= decay
        let next = move(movement, speed: speed, seconds: seconds, maximum: maximum)
        if abs(velocity) < 1 { isCoasting = false }
        return next
    }

    private static func elapsed(since previous: TimeInterval?, at time: TimeInterval) -> TimeInterval {
        guard let previous, time >= previous, time - previous < dragReleaseLimit else { return frameInterval }
        return max(time - previous, 1.0 / 1000)
    }

    private static func movement(_ delta: Double, elapsed: TimeInterval, maximum: Int) -> Double {
        guard delta.isFinite else { return 0 }
        let distance = min(max(delta, -240), 240)
        let pointsPerFrame = abs(distance) * frameInterval / elapsed
        let speed = min(max((pointsPerFrame - 2) / 24, 0), 1)
        let acceleration = Double(min(maximum / 60, 15)) * speed * speed
        return distance * (1 + acceleration) / pointsPerSecond
    }

    private mutating func move(_ movement: Double, speed: Double, seconds: Int, maximum: Int) -> Int {
        guard movement != 0 else { return seconds }
        impactVelocity = nil
        let total = remainder + movement
        let rounded = total.rounded()
        let distance = abs(total - rounded) < 1e-9 ? rounded : total
        if (distance < 0 && distance <= -Double(seconds - 1))
            || (distance > 0 && distance >= Double(maximum - seconds)) {
            self = Self()
            let impulse = min(max(abs(speed), 14), 64)
            impactVelocity = distance < 0 ? -impulse : impulse
            return distance < 0 ? 1 : maximum
        }
        let whole = Int(distance.rounded(.toNearestOrEven))
        remainder = distance - Double(whole)
        return seconds + whole
    }
}

struct DialSettle {
    static let duration: TimeInterval = 0.65
    let displacement: Double
    let velocity: Double

    static func restoring(from displayed: Double, to seconds: Int) -> Self {
        let distance = displayed - Double(seconds)
        return Self(displacement: min(max(distance, -5), 5), velocity: 0)
    }

    func offset(at elapsed: TimeInterval) -> Double {
        guard elapsed < Self.duration else { return 0 }
        let frequency = 28.0
        let damping = frequency * 0.35
        let oscillation = sqrt(frequency * frequency - damping * damping)
        let phase = elapsed * oscillation
        let amplitude = (velocity + damping * displacement) / oscillation
        return exp(-damping * elapsed) * (displacement * cos(phase) + amplitude * sin(phase))
    }
}
