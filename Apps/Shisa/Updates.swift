import AppKit
import Foundation
import os
import ShisaAppKit
import ShisaCore
import ShisaRelease
import Sparkle

enum UpdateMode {
    /// The running app: scheduled checks, and the result in its window.
    case app(AppCore)
    /// One check without a window, for `--probe-updates`.
    case probe
}

@MainActor
final class UpdateController: NSObject {
    static let trustPause: Duration = .seconds(3600)

    let mode: UpdateMode
    let logger = Logger(subsystem: BuildIdentity.current.app, category: "updates")
    let store = TrustStore(appID: BuildIdentity.current.app)
    var controller: SPUStandardUpdaterController!
    var trusted: TrustedManifest?
    var decisions: [GateItem: Result<AcceptedUpdate, UpdateRefusal>] = [:]
    var refusalsThisCycle: [String] = []
    var shownRefusals: Set<String> = []
    var foundVersion: String?
    var probeOutcome: Int32 = 1

    init(mode: UpdateMode) {
        self.mode = mode
    }

    var core: AppCore? {
        if case .app(let core) = mode { core } else { nil }
    }

    nonisolated static var installed: InstalledBuild? {
        try? InstalledBuild(info: Bundle.main.infoDictionary ?? [:])
    }

    nonisolated static var feedURL: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String, !value.isEmpty else { return nil }
        return URL(string: value)
    }

    nonisolated static func builtInKeys() throws -> BuiltInKeys {
        guard let url = Bundle.main.url(forResource: BuiltInKeys.resourceName, withExtension: "json") else {
            throw ManifestError.keys("\(BuiltInKeys.resourceName).json is not in the app")
        }
        return try BuiltInKeys.load(url)
    }

    func report(_ text: String) {
        logger.notice("\(text, privacy: .public)")
        print("shisa-app: updates: \(text)")
        fflush(stdout)
    }

    func start() {
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        Task {
            while await !startUpdater() {
                guard core != nil else { return NSApp.terminate(nil) }
                try? await Task.sleep(for: Self.trustPause)
            }
            if core == nil { controller.updater.checkForUpdateInformation() }
        }
    }

    /// Starts Sparkle when this build trusts its own manifest. Without a network the first trust (D7) fails, so the app
    /// tries again each hour and at each check that the user starts.
    private func startUpdater() async -> Bool {
        if trusted != nil { return true }
        let (found, refusal) = await establishTrust()
        guard let found else {
            core?.updates.checksAre(offBecause: refusal ?? "there is no trusted manifest")
            return false
        }
        guard trusted == nil else { return true }
        trusted = found
        do {
            try controller.updater.start()
        } catch {
            trusted = nil
            report("Sparkle did not start: \(error.localizedDescription)")
            core?.updates.checksAre(offBecause: error.localizedDescription)
            return false
        }
        core?.updates.checksAre(offBecause: nil)
        report("updater started: build \(Self.installed?.build ?? 0), feed \(Self.feedURL?.absoluteString ?? "-"), last accepted \(found.hash.prefix(12))")
        return true
    }

    private func establishTrust() async -> (trusted: TrustedManifest?, refusal: String?) {
        func off(_ reason: String) -> (TrustedManifest?, String?) {
            report("update checks off: \(reason)")
            return (nil, reason)
        }
        if BuildIdentity.current.isContributor { return off("this contributor build has updates disabled") }
        guard let installed = Self.installed, let feed = Self.feedURL else {
            return off("CFBundleVersion, ShisaSecurityEpoch or SUFeedURL missing")
        }
        let keys: BuiltInKeys
        do {
            keys = try Self.builtInKeys()
        } catch {
            return off("\(error)")
        }
        guard !keys.isPlaceholder else { return off("this build has placeholder manifest keys") }
        let store = store
        let result = await OffMain.value { store.establish(own: installed, keys: keys, fetcher: HTTPManifestFetcher(feed: feed)) }
        for event in result.events {
            switch event {
            case .pendingCommitted(let trusted): report("pending manifest committed as last accepted \(trusted.hash)")
            case .pendingKept(let refusal): report("pending manifest kept, not committed: \(refusal)")
            case .firstTrust(let trusted): report("first trust (D7): last accepted manifest \(trusted.hash) for build \(trusted.build)")
            case .alreadyTrusted: break
            case .newerTrusted(let trusted): report("last accepted manifest is for the newer build \(trusted.build)")
            case .olderReplaced(let stored): report("the state of the older build \(stored.build) (\(stored.hash)) is replaced by this build's own manifest (D7)")
            }
        }
        if let refusal = result.refusal {
            report("update checks off until this build's manifest is trusted (D7): \(refusal)")
        }
        return (result.trusted, result.refusal.map { "the release manifest of this build is not trusted yet (\($0))" })
    }

    func checkNow() {
        Task {
            guard await startUpdater() else {
                showAlert(title: "Updates are off", text: "Shisa cannot check for updates until it trusts the release manifest of this build. See the log of \(BuildIdentity.current.app).")
                return
            }
            Windows.activate()
            controller.checkForUpdates(nil)
        }
    }

    func showAlert(title: String, text: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        Windows.activate()
        alert.runModal()
    }

    func gate(_ appcast: SUAppcast) -> SUAppcastItem {
        guard let installed = Self.installed else { return refuse("CFBundleVersion or ShisaSecurityEpoch missing", version: "-") }
        guard let feed = Self.feedURL else { return refuse("SUFeedURL missing", version: "-") }
        let items = Dictionary(appcast.items.map { ($0.versionString, $0) }, uniquingKeysWith: { first, _ in first })
        var decidedNow: Set<GateItem> = []
        let choice = UpdateGate.choose(items: items.values.map(GateItem.init), installed: installed) { item in
            if let cached = decisions[item] { return cached }
            decidedNow.insert(item)
            let started = Date()
            let decision: Result<AcceptedUpdate, UpdateRefusal>
            do {
                let keys = try Self.builtInKeys()
                decision = UpdateGate.decide(
                    item: item, installed: installed, trusted: trusted, recovery: keys.recovery,
                    fetcher: HTTPManifestFetcher(feed: feed))
            } catch {
                decision = .failure(.manifest(error as? ManifestError ?? .keys("\(error)")))
            }
            decisions[item] = decision
            report("gate: build \(item.version) decided in \(String(format: "%.3f s", Date().timeIntervalSince(started)))")
            return decision
        }
        switch choice {
        case .accepted(let item, let accepted, let skipped):
            for skip in skipped where decidedNow.contains(skip.item) {
                report("gate: skipped build \(skip.item.version): \(skip.refusal)")
            }
            guard let chosen = items[item.version] else { return SUAppcastItem.empty() }
            do {
                try store.savePending(accepted.manifest)
            } catch {
                decisions[item] = .failure(.storeFailed("\(error)"))
                return refuse("the pending manifest cannot be written: \(error)", version: item.version)
            }
            if decidedNow.contains(item) {
                report("GATE ACCEPTED build \(item.version) manifest \(accepted.manifest.hash), pending manifest written to \(store.pendingURL.path)")
            }
            return chosen
        case .refused(let item, let refusal, _):
            guard decidedNow.contains(item) else { return SUAppcastItem.empty() }
            return refuse(refusal.description, version: item.version)
        case .nothing(let skipped):
            guard let newest = skipped.first else {
                report("gate: no appcast item newer than build \(installed.build)")
                return SUAppcastItem.empty()
            }
            guard decidedNow.contains(newest.item) else { return SUAppcastItem.empty() }
            return refuse("no release fits security epoch \(installed.epoch) of this Mac: \(newest.refusal)", version: newest.item.version)
        }
    }

    func refuse(_ reason: String, version: String) -> SUAppcastItem {
        report("GATE REFUSED build \(version): \(reason)")
        refusalsThisCycle.append("Build \(version): \(reason)")
        return SUAppcastItem.empty()
    }
}

extension GateItem {
    init(_ item: SUAppcastItem) {
        let enclosure = item.propertiesDictionary["enclosure"] as? [String: Any] ?? [:]
        self.init(version: item.versionString, edSignature: enclosure["sparkle:edSignature"] as? String, length: item.contentLength)
    }
}

extension UpdateController: SPUUpdaterDelegate {
    func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        gate(appcast)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        report("sparkle: valid update \(item.versionString)")
        foundVersion = item.displayVersionString
        probeOutcome = 0
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        report("sparkle: no update found: \(error.localizedDescription)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        guard case .success(let accepted) = decisions[GateItem(item)] else {
            report("will install \(item.versionString) with no accepted manifest; postinstall will refuse it")
            return
        }
        do {
            try store.savePending(accepted.manifest)
            report("will install \(item.versionString); pending manifest \(accepted.manifest.hash)")
        } catch {
            report("will install \(item.versionString); pending manifest not written: \(error)")
        }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        report("sparkle: aborted: \(error.localizedDescription)")
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        let refusals = refusalsThisCycle
        let found = foundVersion
        refusalsThisCycle = []
        foundVersion = nil
        decisions = decisions.filter { if case .success = $0.value { true } else { false } }
        guard let core else {
            report("probe finished: \(refusals.isEmpty ? (probeOutcome == 0 ? "update accepted" : "no update") : "refused")")
            if !refusals.isEmpty { probeOutcome = 2 }
            NSApp.terminate(nil)
            return
        }
        core.updates.finishedCheck(Self.resultText(refusals: refusals, found: found, error: error as NSError?))
        guard !refusals.isEmpty, updateCheck == .updates || !shownRefusals.isSuperset(of: refusals) else { return }
        shownRefusals.formUnion(refusals)
        showAlert(
            title: "Shisa refused an update",
            text: refusals.joined(separator: "\n") + "\n\nShisa did not download or install it. Sparkle's \"up to date\" message does not apply.")
    }

    static func resultText(refusals: [String], found: String?, error: NSError?) -> String {
        if !refusals.isEmpty { return "Refused. " + refusals.joined(separator: " ") }
        if let found { return "Version \(found) is available" }
        guard let error, !(error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue)) else { return "Shisa is up to date" }
        return "The check failed: \(error.localizedDescription)"
    }

    /// The text is the daemon's neutral reason, so the user sees why the update waits (Mac app spec 5.13).
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard let core else { return }
        let reasons = core.updates.reasonsToWait(core.model.state)
        guard reasons.isEmpty else {
            throw NSError(domain: BuildIdentity.current.app, code: 1, userInfo: [
                NSLocalizedDescriptionKey: "An update must wait: \(reasons.joined(separator: "; ")). Shisa checks again later.",
            ])
        }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let core else { return false }
        Task {
            await core.updates.waitUntilFree()
            installHandler()
        }
        return true
    }
}

@MainActor
final class UpdateProbeDelegate: NSObject, NSApplicationDelegate {
    let updates = UpdateController(mode: .probe)

    func applicationDidFinishLaunching(_ notification: Notification) {
        updates.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        exit(updates.probeOutcome)
    }
}

@MainActor
func runUpdateProbe() -> Never {
    let app = NSApplication.shared
    let delegate = UpdateProbeDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}

func printUpdateStatus() -> Never {
    let store = TrustStore(appID: BuildIdentity.current.app)
    let installed = UpdateController.installed
    print("build \(installed.map { String($0.build) } ?? "-") epoch \(installed.map { String($0.epoch) } ?? "-")")
    print("feed \(UpdateController.feedURL?.absoluteString ?? "-")")
    switch Result(catching: UpdateController.builtInKeys) {
    case .success(let keys):
        print("manifest key \(keys.manifest.fingerprint) recovery key \(keys.recovery.fingerprint)\(keys.isPlaceholder ? " (placeholder)" : "")")
    case .failure(let error):
        print("manifest keys: \(error)")
    }
    if let trusted = store.lastAccepted() {
        print("last accepted \(trusted.hash) build \(trusted.build) key \(trusted.keys.fingerprint)")
    } else {
        print("last accepted: none (update checks off until D7 first trust)")
    }
    print("pending \(store.pending() == nil ? "none" : store.pendingURL.path)")
    exit(0)
}
