import AppKit
import Foundation
import ShisaClient
import ShisaCore
import Testing
@testable import ShisaAppKit

@Suite struct StateTests {
    static let check = CheckReference(.codeSignature)

    func state(_ report: StatusReport?, items: [ListItem] = [], unreachable: String? = nil, off: Bool = false, unmounted: TimeInterval? = nil,
               finished: Bool = true) -> AppState {
        AppState(report: report, items: items, unreachable: unreachable, fileSystemOff: off,
                 unmountedSince: unmounted.map { Sample.now.addingTimeInterval(-$0) }, setupFinished: finished, now: Sample.now)
    }

    @Test func theIconShowsEachState() {
        #expect(state(.sample()).icon == .ready)
        #expect(state(.sample(grants: [Sample.grant("a", 60)])).icon == .open)
        #expect(state(.sample(grants: [Sample.grant("a", -1)])).icon == .ready, "an approval that ended does not count")
        #expect(state(nil, unreachable: "no answer").icon == .problem)
        #expect(state(.sample(), finished: false).icon == .setup)
        #expect(state(nil, unreachable: "no answer", finished: false).icon == .setup, "a new install has no daemon yet")
        #expect(state(.sample(mounted: false), off: true).icon == .problem)
    }

    @Test func theOverviewShowsTheDaemonEvidenceForAFailedCheck() {
        let app = "/Applications/Shisa.app"
        let provider = RuntimeChecks.runningModule(path: ModuleRegistration.modulePath(app: app), daemonApp: app, build: .unknown)
        let epoch = RuntimeChecks.storeEpoch(bundle: 5, store: 2)
        var providerFailure = StatusReport(mounted: false, gateMode: .hold, grants: [], problems: [], checks: [provider.result])
        providerFailure.nativeCheck = provider
        var epochFailure = StatusReport(closed: .closed(epoch))
        epochFailure.nativeCheck = epoch

        #expect(state(providerFailure).problem?.detail == provider.detail)
        #expect(state(providerFailure).problem?.fix == provider.fix)
        #expect(state(epochFailure).problem?.detail == epoch.detail)
        #expect(state(epochFailure).problem?.fix == epoch.fix)
    }

    @Test func aVaultThatIsNotMountedIsAProblemOnlyAfterAWhile() {
        #expect(state(.sample(mounted: false), unmounted: 10).problem == nil)
        #expect(state(.sample(mounted: false), unmounted: AppState.mountPatience).problem?.pane == .fileSystemExtensions)
    }

    @Test func theLineSaysWhatIsOpen() {
        let items = [Sample.item("~/a", id: "a"), Sample.item("~/b", id: "b")]
        #expect(state(.sample(), items: items).line == "2 files protected, none open")
        #expect(state(.sample(grants: [Sample.grant("a", 60)]), items: items).line == "1 file open until \(ClockText.time(Sample.now.addingTimeInterval(60)))")
        #expect(state(.sample(mounted: false), off: true).line.hasPrefix("Problem: "))
    }

    @Test func aGroupThatUnlocksTogetherIsOneLine() {
        let items = [Sample.item("~/a", id: "a", groups: ["aws"]), Sample.item("~/b", id: "b", groups: ["aws"]), Sample.item("~/c", id: "c")]
        let groups = [GroupInfo(name: "aws", unlockTogether: true, files: 2)]
        let grants = [Sample.grant("a", 120), Sample.grant("b", 120), Sample.grant("c", 60)]
        #expect(state(.sample(grants: grants, groups: groups), items: items).approvals.map(\.name) == ["~/c", "Group aws (2 files)"])
        #expect(state(.sample(grants: Array(grants.prefix(1)), groups: groups), items: items).approvals.map(\.name) == ["~/a"])
    }

    @Test func theMenuHasTheItemsOfTheSpec() {
        func titles(_ state: AppState) -> [String] {
            MenuContents.entries(state).compactMap { if case .command(let command) = $0 { command.title } else { nil } }
        }
        #expect(titles(state(.sample())) == ["Lock Now", "Open Shisa…", "Check for Updates…", "Quit Shisa"])
        #expect(titles(state(.sample(), finished: false)).contains("Finish Setup…"))
        #expect(MenuContents.entries(state(.sample())).contains(.command(MenuCommand(.lockNow, "Lock Now", isEnabled: true))))
        #expect(MenuContents.entries(state(nil, unreachable: "x")).contains(.command(MenuCommand(.lockNow, "Lock Now", isEnabled: false))))
    }

    @Test func theMenuKeepsALongListOfApprovalsShort() {
        let grants = (0..<15).map { Sample.grant("f\($0)", Double(60 + $0)) }
        let texts = MenuContents.entries(state(.sample(grants: grants))).filter { if case .text = $0 { true } else { false } }
        #expect(texts.count == 1 + MenuContents.approvalLimit + 1)
        #expect(texts.last == .text("and 5 more"))
    }
}

@MainActor
@Suite struct MenuBarIconTests {
    @Test func theIconIsHiddenAtFirst() async {
        let fixture = Fixture()
        await fixture.core.model.refresh()
        #expect(!fixture.core.model.showsMenuBarIcon)
        #expect(fixture.core.model.menuBarIcon == nil)
    }

    @Test func aChangeWorksAtOnceAndStays() async {
        let fixture = Fixture()
        fixture.preferences.setupFinished = true
        await fixture.core.model.refresh()
        var shown: [IconState?] = []
        fixture.core.model.changed = { shown.append(fixture.core.model.menuBarIcon) }
        fixture.core.model.showsMenuBarIcon = true
        fixture.core.model.showsMenuBarIcon = false
        #expect(shown == [.ready, nil])
        fixture.core.model.showsMenuBarIcon = true
        #expect(AppModel(client: fixture.daemon.client(), preferences: fixture.preferences).showsMenuBarIcon)
    }

    @Test func neitherAnOpenSetupNorAProblemShowsAHiddenIcon() async {
        let fixture = Fixture()
        await fixture.core.model.refresh()
        #expect(fixture.core.model.state.icon == .setup)
        #expect(fixture.core.model.menuBarIcon == nil)
        fixture.preferences.setupFinished = true
        fixture.daemon.change { $0.unreachable = true }
        await fixture.core.model.refresh()
        #expect(fixture.core.model.state.icon == .problem)
        #expect(fixture.core.model.menuBarIcon == nil)
    }

    @Test func eachStateHasAnImage() {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Apps/Icon/MenuBar").standardizedFileURL
        let files = ["MenuBarTemplate", "MenuBarColor"].flatMap { [$0 + ".png", $0 + "@2x.png"] }
        for file in files { #expect(FileManager.default.fileExists(atPath: folder.appending(path: file).path(percentEncoded: false)), "\(file)") }
        let icon = MenuBarIcon(template: NSImage(contentsOf: folder.appending(path: files[0])) ?? NSImage(),
                               color: NSImage(contentsOf: folder.appending(path: files[2])) ?? NSImage())
        var pictures = Set<Data>()
        for state in IconState.allCases {
            let image = icon.image(state)
            #expect(image.isTemplate == (state != .open), "only the state with open files has colors")
            pictures.insert(image.tiffRepresentation ?? Data())
            #expect(image.accessibilityDescription == state.accessibilityLabel)
        }
        #expect(pictures.count == IconState.allCases.count, "each state looks different")
    }
}

@Suite struct OpenTargetTests {
    @Test(arguments: [OpenTarget.wake, .window(.overview), .window(.settings), .window(.overview, check: "mount"), .setup, .settings(.notifications), .checkForUpdates])
    func aTargetSurvivesItsFields(_ target: OpenTarget) {
        #expect(OpenTarget(fields: target.fields) == target)
    }

    @Test func unknownFieldsOpenNothing() {
        #expect(OpenTarget(fields: ["open": "file", "path": "/etc/passwd"]) == nil)
        #expect(OpenTarget(fields: ["open": "window", "part": "nothing"]) == nil)
        #expect(OpenTarget(fields: ["path": "/"]) == nil)
    }

    @Test func theArgumentsOpenTheirWindows() {
        #expect(OpenTarget(.window(part: "activity")) == .window(.activity))
        #expect(OpenTarget(.window(part: "other")) == .window(.overview))
        #expect(OpenTarget(.setup) == .setup)
        #expect(OpenTarget(.status) == nil)
    }
}

@Suite struct CopyPlanTests {
    static let identity = BuildIdentity.current

    @Test func onlyLaunchdItselfStartsTheAgentCopy() {
        #expect(LaunchOrigin(service: Self.identity.appAgent, parent: 1) == .agent)
        #expect(LaunchOrigin(service: Self.identity.appAgent, parent: 500) == .other, "a child of the app inherits the name")
        #expect(LaunchOrigin(service: "application.\(Self.identity.app).1.2", parent: 1) == .launchServices)
        #expect(LaunchOrigin(service: nil, parent: 1) == .other)
    }

    @Test func theCopiesAgreeOnOneApp() {
        #expect(CopyPlan(origin: .agent, agentEnabled: true, target: .wake) == .agentCopy)
        #expect(CopyPlan(origin: .launchServices, agentEnabled: true, target: .setup) == .handOver(.setup))
        #expect(CopyPlan(origin: .launchServices, agentEnabled: true, target: .wake) == .courier)
        #expect(CopyPlan(origin: .other, agentEnabled: true, target: .wake) == .handOver(.wake))
        #expect(CopyPlan(origin: .launchServices, agentEnabled: false, target: .setup) == .directCopy(.setup))
    }
}
