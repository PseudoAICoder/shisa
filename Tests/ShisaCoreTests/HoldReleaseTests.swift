import Foundation
import ShisaTestSupport
import Testing
@testable import ShisaCore

@Suite struct HoldReleaseTests {
    struct Clock {
        var release = HoldRelease()
        var now: TimeInterval = 1000

        mutating func run(for seconds: TimeInterval, every interval: TimeInterval = 1, installer: Bool = false, uuid: String? = "U1") -> [HoldRelease.Step] {
            var steps: [HoldRelease.Step] = []
            let end = now + seconds
            while now < end {
                now += interval
                steps.append(release.step(installerRunning: installer, installed: uuid.map(HoldReleaseTests.copy), now: now))
            }
            return steps
        }
    }

    static func copy(_ uuid: String) -> ModuleCopy {
        ModuleCopy(identifier: "tech.samma.apps.shisa.fs", version: "", path: "/A/Shisa.app/Contents/Extensions/ShisaFS.appex", uuid: uuid)
    }

    @Test func removesOnlyAfterTheRegistrationStaysTheSameForTheQuietTime() {
        var clock = Clock()
        #expect(clock.run(for: HoldRelease.quietSeconds).allSatisfy { $0 == .wait })
        #expect(clock.run(for: 1) == [.remove])
    }

    @Test func theQuietTimeIsClockTimeNotTheNumberOfChecks() {
        var fast = Clock()
        #expect(fast.run(for: HoldRelease.quietSeconds - 1, every: 0.25).allSatisfy { $0 == .wait })
        var slow = Clock()
        let steps = slow.run(for: HoldRelease.quietSeconds + 3, every: 3)
        #expect(steps.count < Int(HoldRelease.quietSeconds))
        #expect(steps.last == .remove)
    }

    @Test func aRunningInstallerStartsTheQuietTimeAgain() {
        var clock = Clock()
        _ = clock.run(for: HoldRelease.quietSeconds - 1)
        #expect(clock.run(for: 60, installer: true).allSatisfy { $0 == .wait })
        #expect(clock.run(for: HoldRelease.quietSeconds).allSatisfy { $0 == .wait })
        #expect(clock.run(for: 1) == [.remove])
    }

    @Test func aNewUUIDStartsTheQuietTimeAgain() {
        var clock = Clock()
        _ = clock.run(for: HoldRelease.quietSeconds - 1)
        #expect(clock.run(for: 1, uuid: "U2") == [.wait])
        #expect(clock.run(for: HoldRelease.quietSeconds - 1, uuid: "U2").allSatisfy { $0 == .wait })
        #expect(clock.run(for: 1, uuid: "U2") == [.remove])
    }

    @Test func registersTheInstalledCopyAgainWhenItStaysMissingAndNeverRemovesWithoutIt() {
        var clock = Clock()
        let steps = clock.run(for: 3 * (HoldRelease.missingSeconds + 2), uuid: nil)
        #expect(!steps.contains(.remove))
        #expect(steps.filter { $0 == .registerInstalled }.count == 3)
        #expect(steps.firstIndex(of: .registerInstalled) == Int(HoldRelease.missingSeconds) + 1)
    }

    @Test func aHoldWithoutAMarkerGoesAfterOneTryToRegisterAndOnlyTheFirstOneWaits() {
        var release = HoldRelease()
        var steps: [String] = []
        func remove() -> Bool {
            release.removeWithoutMarker(registerInstalled: { steps.append("register") }, remove: { steps.append("remove") })
        }
        #expect(remove())
        #expect(steps == ["register", "remove"])
        #expect(!remove() && !remove())
        #expect(steps.count == 6)

        _ = release.step(installerRunning: true, installed: nil, now: 1)
        #expect(remove())
    }

    @Test func anInstallerCountsOnlyWhenItsCodeMeetsTheRequirementForItsName() {
        let genuine: (pid_t, String) -> Bool = { _, _ in true }
        let fake: (pid_t, String) -> Bool = { _, _ in false }
        #expect(InstallerProcesses.running([(1, "launchd"), (40, "installer")], meets: genuine))
        #expect(InstallerProcesses.running([(41, "Autoupdate")], meets: genuine))
        #expect(!InstallerProcesses.running([(1, "launchd"), (42, "system_installd")], meets: genuine))
        #expect(!InstallerProcesses.running([(40, "installer"), (41, "Autoupdate")], meets: fake))

        var asked: [(pid_t, String)] = []
        _ = InstallerProcesses.running([(40, "installer"), (41, "Autoupdate"), (42, "Installer")]) { pid, requirement in
            asked.append((pid, requirement))
            return false
        }
        #expect(asked.map(\.0) == [40, 41, 42])
        #expect(asked[0].1 == "anchor apple")
        #expect(asked[1].1.contains("certificate leaf[subject.OU] = \"\(BuildIdentity.teamID)\""))
        #expect(asked[2].1 == "anchor apple")
    }

    @Test func aScopedHoldWaitsOnlyForTheRecordedRootProcess() {
        let layout = InstallLayout(flavor: .debug)
        let files = FakeFiles(statuses: [layout.holdProcess: FileStatus(owner: 0, mode: 0o644, kind: .file)])
        func running(_ process: (owner: uid_t, started: Int64)?) -> Bool {
            InstallerProcesses.running(layout: layout, holdStarted: 1000, files: files,
                                       read: { _ in "1000 40 995\n" }, identity: { pid in
                #expect(pid == 40)
                return process
            }, legacy: {
                Issue.record("another installer cannot extend a scoped hold")
                return true
            })
        }
        #expect(running((0, 995)))
        #expect(!running(nil))
        #expect(!running((0, 996)))
        #expect(!running((501, 995)))
    }

    @Test func legacyHoldsStillUseTheInstallerCheck() {
        let layout = InstallLayout(flavor: .debug)
        let root = FileStatus(owner: 0, mode: 0o644, kind: .file)
        let user = FileStatus(owner: 501, mode: 0o644, kind: .file)
        let cases: [(FileStatus?, String?)] = [(nil, nil), (user, "1000 40 995"), (root, "999 40 995"), (root, "1000 1 995")]
        for (status, text) in cases {
            let files = FakeFiles(statuses: status.map { [layout.holdProcess: $0] } ?? [:])
            #expect(InstallerProcesses.running(layout: layout, holdStarted: 1000, files: files, read: { _ in text }, identity: { _ in
                Issue.record("untrusted or stale process identity")
                return nil
            }, legacy: { true }))
        }
    }

    @Test func aProcessThatOnlyTakesTheNameOfTheInstallerIsNotOne() {
        #expect(!InstallerProcesses.list().isEmpty)
        #expect(!InstallerProcesses.meets(getpid(), InstallerProcesses.appleInstaller))
    }
}

@Suite struct UpdateHoldMarkerTests {
    static let hold = "/Users/me/Library/Application Support/tech.samma.apps.shisa/update-hold"
    static let rootFile = FileStatus(owner: 0, mode: 0o644, kind: .file)
    static let rootFolder = FileStatus(owner: 0, mode: 0o755, kind: .directory)
    static let now: TimeInterval = 2_000_000_000

    static func verdict(marker: FileStatus? = rootFile, folder: FileStatus? = rootFolder, contents: String? = nil,
                        now: TimeInterval = now) -> UpdateHoldMarker.Verdict {
        UpdateHoldMarker.verdict(marker: marker, folder: folder,
                                 contents: contents ?? "hold=\(hold)\nstarted=\(Int(Self.now) - 10)\n", hold: hold, now: now)
    }

    @Test func aRootOwnedMarkerThatNamesTheHoldMakesItCount() {
        #expect(Self.verdict() == .current(started: Self.now - 10))
    }

    @Test func theUserCannotMakeTheHoldCountWithAFileOfTheirOwn() {
        #expect(Self.verdict(marker: nil) == .missing)
        #expect(Self.verdict(marker: FileStatus(owner: 501, mode: 0o644, kind: .file)) == .notRootOnly)
        #expect(Self.verdict(marker: FileStatus(owner: 0, mode: 0o666, kind: .file)) == .notRootOnly)
        #expect(Self.verdict(marker: FileStatus(owner: 0, mode: 0o644, kind: .symlink)) == .notRootOnly)
        #expect(Self.verdict(folder: FileStatus(owner: 501, mode: 0o755, kind: .directory)) == .notRootOnly)
        #expect(Self.verdict(folder: FileStatus(owner: 0, mode: 0o775, kind: .directory)) == .notRootOnly)
        #expect(Self.verdict(folder: nil) == .notRootOnly)
    }

    @Test func theMarkerMustNameThisHoldAndBeWellFormed() {
        #expect(Self.verdict(contents: "hold=/Users/other/x\nstarted=\(Int(Self.now))\n") == .otherHold)
        #expect(Self.verdict(contents: "hold=\(Self.hold)\n") == .unreadable)
        #expect(Self.verdict(contents: "hold=\(Self.hold)\nstarted=soon\n") == .unreadable)
        #expect(Self.verdict(contents: "hold=\(Self.hold)\nstarted=1\nhold=/x\n") == .unreadable)
        #expect(Self.verdict(contents: "") == .unreadable)
    }

    @Test func theLimitCountsFromThePreinstallTimeSoTogglingTheFolderDoesNotResetIt() {
        let started = Int(Self.now)
        let contents = "hold=\(Self.hold)\nstarted=\(started)\n"
        #expect(Self.verdict(contents: contents, now: Self.now + UpdateHoldMarker.limitSeconds - 1) == .current(started: Self.now))
        #expect(Self.verdict(contents: contents, now: Self.now + UpdateHoldMarker.limitSeconds) == .expired)
        #expect(Self.verdict(contents: contents, now: Self.now - UpdateHoldMarker.futureSlackSeconds - 1) == .expired)
    }

    @Test func theMarkerIsInTheRootOwnedInstallFolder() {
        let layout = InstallLayout(identity: .officialFixture(.release))
        #expect(layout.holdMarker == "/Library/Application Support/Shisa/update-hold.marker")
        #expect(InstallLayout(identity: .officialFixture(.debug)).holdMarker == "/Library/Application Support/Shisa Debug/update-hold.marker")
        let files = FakeFiles(statuses: [layout.holdMarker: Self.rootFile, layout.folder: Self.rootFolder])
        let verdict = UpdateHoldMarker.verdict(layout: layout, hold: Self.hold, now: Self.now, files: files) { path in
            path == layout.holdMarker ? "hold=\(Self.hold)\nstarted=\(Int(Self.now))\n" : nil
        }
        #expect(verdict == .current(started: Self.now))
    }
}
