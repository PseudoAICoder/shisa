import Testing
@testable import ShisaAppKit

@Suite struct SettingsDialTests {
    @Test func slowReleaseSnapsToNearestSecondWithoutChangingValueDuringBounce() {
        for direction in [-1.0, 1.0] {
            var motion = SettingsDialMotion()
            var seconds = 60
            for i in 0..<4 {
                seconds = motion.drag(direction, at: Double(i) / 60, seconds: seconds, maximum: 900)
            }
            motion.release(at: 0.3)
            #expect(!motion.isCoasting)
            #expect(seconds == 60 - Int(direction))
            let spring = DialSettle(displacement: motion.remainder, velocity: motion.velocity)
            #expect(abs(spring.offset(at: 0) - direction / 3) < 0.0001)
            #expect(spring.offset(at: 0.12) * direction < 0)
            #expect(spring.offset(at: 1) == 0)
            #expect(motion.coast(for: 1, seconds: seconds, maximum: 900) == seconds)
        }
    }

    @Test func trackpadAlsoRoundsToNearestSecond() {
        var motion = SettingsDialMotion()
        var seconds = 60
        for i in 0..<4 {
            seconds = motion.scroll(1, at: Double(i) / 60, seconds: seconds, maximum: 900)
        }
        #expect(seconds == 61)
        #expect(abs(motion.remainder) < 0.5)
    }

    @Test func accessTimesIncludeHoursMinutesAndSeconds() {
        for setting in [SettingsDuration.maxApprove, .maxLease] {
            #expect(setting.timeBreakdown("28800") == "8 h 0 m 0 s")
            #expect(setting.timeBreakdown("3661") == "1 h 1 m 1 s")
            #expect(setting.timeBreakdown("86400") == "24 h 0 m 0 s")
            #expect(setting.timeBreakdown("86401") == nil)
        }
        #expect(SettingsDuration.window.timeBreakdown("60") == nil)
    }

    @Test func slowDragAccumulatesOneSecondAtATimeAndDoesNotCoast() {
        var motion = SettingsDialMotion()
        var seconds = 60
        for index in 0..<6 {
            seconds = motion.drag(-1, at: Double(index) / 60, seconds: seconds, maximum: 86_400)
        }
        #expect(seconds == 61)
        motion.release(at: 0.1)
        #expect(!motion.isCoasting)
        #expect(motion.coast(for: 0.1, seconds: seconds, maximum: 86_400) == seconds)
    }

    @Test func aPauseBeforeReleaseStopsMomentum() {
        var motion = SettingsDialMotion()
        let seconds = motion.drag(-20, at: 10, seconds: 28_800, maximum: 86_400)
        #expect(seconds > 28_800)
        motion.release(at: 10.2)
        #expect(!motion.isCoasting)
    }

    @Test func fastReleaseCoastsAndSlowsToAStop() {
        var motion = SettingsDialMotion()
        let start = motion.drag(-13, at: 1, seconds: 28_800, maximum: 86_400)
        motion.release(at: 1.01)
        #expect(motion.isCoasting)
        let first = motion.coast(for: 0.1, seconds: start, maximum: 86_400)
        let second = motion.coast(for: 0.1, seconds: first, maximum: 86_400)
        #expect(first > start)
        #expect(second > first)
        #expect(second - first < first - start)

        let end = motion.coast(for: 4, seconds: second, maximum: 86_400)
        #expect(end >= second)
        #expect(!motion.isCoasting)
        #expect(motion.coast(for: 0.1, seconds: end, maximum: 86_400) == end)
    }

    @Test func coastStopsAtBothBounds() {
        var increasing = SettingsDialMotion()
        let value = increasing.drag(-12, at: 0, seconds: 86_380, maximum: 86_400)
        increasing.release(at: 0.01)
        #expect(increasing.isCoasting)
        #expect(increasing.coast(for: 1, seconds: value, maximum: 86_400) == 86_400)
        #expect(!increasing.isCoasting)

        var decreasing = SettingsDialMotion()
        let next = decreasing.drag(12, at: 0, seconds: 21, maximum: 86_400)
        decreasing.release(at: 0.01)
        #expect(decreasing.isCoasting)
        #expect(decreasing.coast(for: 1, seconds: next, maximum: 86_400) == 1)
        #expect(!decreasing.isCoasting)
    }

    @Test func dragCanReverseImmediatelyAtAnIntBound() {
        var motion = SettingsDialMotion()
        #expect(motion.drag(-120, at: 2, seconds: .max - 1, maximum: .max) == .max)
        motion.release(at: 2.01)
        #expect(!motion.isCoasting)
        var seconds = Int.max
        for index in 0..<4 {
            seconds = motion.drag(1.5, at: 3 + Double(index) / 60, seconds: seconds, maximum: .max)
        }
        #expect(seconds == .max - 1)
    }

    @Test func accelerationUsesSpeedAcrossMouseEventRates() {
        func adjusted(at eventsPerSecond: Int) -> Int {
            var motion = SettingsDialMotion()
            var seconds = motion.drag(0, at: 0, seconds: 28_800, maximum: 86_400)
            let delta = 600.0 / Double(eventsPerSecond)
            for event in 1...eventsPerSecond {
                seconds = motion.drag(delta, at: Double(event) / Double(eventsPerSecond),
                                      seconds: seconds, maximum: 86_400)
            }
            return seconds
        }
        #expect(adjusted(at: 60) == adjusted(at: 120))
    }

    @Test func accessLimitsMatchDefaultAccessSpeedForBothInputs() {
        for limit in [SettingsDuration.maxApprove, .maxLease] {
            var access = SettingsDialMotion()
            var window = SettingsDialMotion()
            let a = access.drag(-18, at: 0, seconds: 400, maximum: limit.maximum)
            let b = window.drag(-18, at: 0, seconds: 400, maximum: SettingsDuration.window.maximum)
            #expect(a == b && a > 400)
            #expect(access.scroll(14, at: 1, seconds: a, maximum: limit.maximum)
                    == window.scroll(14, at: 1, seconds: b, maximum: SettingsDuration.window.maximum))
        }
    }

    @Test func nativeScrollChangesValuesWithoutStartingCustomMomentum() {
        var motion = SettingsDialMotion()
        let end = motion.scroll(20, at: 0, seconds: 200, maximum: 900)
        #expect(end > 200)
        #expect(!motion.isCoasting)
        #expect(motion.scroll(-1_000, at: 1, seconds: end, maximum: 900) == 1)
        #expect(motion.scroll(1_000, at: 2, seconds: 880, maximum: 900) == 900)
    }
}
