import AppKit
import Foundation
import os
import ShisaAppKit
import ShisaCore
import ShisaRelease
import Sparkle

enum UpdateMode {
    case app(AppCore)
    case probe
}

@MainActor
final class UpdateController: NSObject {
    private struct ApprovedUpdate: Equatable {
        let item: GateItem
        let packageURL: URL
        let selection: TrustStore.Selection?
        let accepted: AcceptedUpdate

        func matches(_ candidate: SUAppcastItem) -> Bool {
            candidate.signingValidationStatus == .succeeded && candidate.installationType == "package"
                && GateItem(candidate) == item && candidate.fileURL == packageURL
        }
    }

    static let trustPause: Duration = .seconds(3600)

    let mode: UpdateMode
    let logger = Logger(subsystem: BuildIdentity.current.app, category: "updates")
    let store = TrustStore(appID: BuildIdentity.current.app)
    private var updater: SPUUpdater!
    private var approvedUpdate: ApprovedUpdate?
    private var cycleItem: SUAppcastItem?
    private var discardResumableUpdate = false
    private var installationApproval: Task<Void, Never>?
    var trusted: TrustedManifest?
    var selection: TrustStore.Selection?
    var decisions: [GateItem: Result<AcceptedUpdate, UpdateRefusal>] = [:]
    var refusalsThisCycle: [String] = []
    var shownRefusals: Set<String> = []
    var foundVersion: String?
    var probeOutcome: Int32 = 1
    var installation: TrustStore.Installation?
    var installerStarted = false
    var recheckAfterCycle = false
    var stagingRetry = false

    init(mode: UpdateMode) {
        self.mode = mode
    }

    var core: AppCore? {
        if case .app(let core) = mode { core } else { nil }
    }

    nonisolated static var installed: InstalledBuild? {
        try? InstalledBuild(info: Bundle.main.infoDictionary ?? [:])
    }

    nonisolated static var installedFeedURL: URL? {
        if let own = installed, let feeds = own.feeds { return feeds.installed.url }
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
        updater = makeUpdater()
        if let model = core?.updates {
            model.switchTo = { [weak self] channel in self?.requestSwitch(to: channel) }
            model.cancelSwitch = { [weak self] in self?.cancelSwitch() }
            model.retrySwitch = { [weak self] in self?.checkChannel(retry: true) }
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(channelChanged),
                name: Notification.Name("\(BuildIdentity.current.app).update-channel-changed"), object: nil)
        }
        refreshChannels()
        Task {
            while await !startUpdater() {
                guard core != nil else { return NSApp.terminate(nil) }
                try? await Task.sleep(for: Self.trustPause)
            }
            if core == nil { updater.checkForUpdateInformation() }
        }
    }

    private func startUpdater() async -> Bool {
        if trusted != nil { return true }
        let (found, refusal) = await establishTrust()
        guard let found else {
            core?.updates.checksAre(offBecause: refusal ?? "There is no trusted manifest.")
            return false
        }
        guard trusted == nil else { return true }
        trusted = found
        do {
            try updater.start()
        } catch {
            trusted = nil
            report("Sparkle did not start: \(error.localizedDescription)")
            core?.updates.checksAre(offBecause: error.localizedDescription)
            return false
        }
        core?.updates.checksAre(offBecause: nil)
        refreshChannels()
        report("updater started: build \(Self.installed?.build ?? 0), feed \(feedURLString(for: updater) ?? "-"), last accepted \(found.hash.prefix(12))")
        return true
    }

    private func establishTrust() async -> (trusted: TrustedManifest?, refusal: String?) {
        func off(_ reason: String) -> (TrustedManifest?, String?) {
            report("update checks off: \(reason)")
            return (nil, reason)
        }
        let identity = BuildIdentity.current
        if identity.isContributor { return off("This contributor build has updates disabled.") }
        guard let installed = Self.installed, let feed = Self.installedFeedURL else {
            return off("The build, security epoch, or approved update feed is invalid.")
        }
        let store = store
        let app = InstalledApp(url: Bundle.main.bundleURL)
        let result: (trusted: TrustedManifest?, events: [TrustStore.Event], refusal: UpdateRefusal?)
        do {
            result = try await OffMain.run {
                try app.verifySignature(requirement: identity.requirement(for: [identity.app]))
                let keys = try Self.builtInKeys()
                guard !keys.isPlaceholder else { throw ManifestError.keys("This build has placeholder manifest keys.") }
                return store.establish(own: installed, keys: keys, fetcher: HTTPManifestFetcher(feed: feed))
            }
        } catch {
            return off("\(error)")
        }
        for event in result.events {
            switch event {
            case .pendingCommitted(let trusted): report("pending manifest committed as last accepted \(trusted.hash)")
            case .reconciled(let trusted): report("verified the signed path to installed build \(trusted.build), manifest \(trusted.hash)")
            case .pendingKept(let refusal): report("pending manifest kept, not committed: \(refusal)")
            case .firstTrust(let trusted): report("first trust (D7): last accepted manifest \(trusted.hash) for build \(trusted.build)")
            case .alreadyTrusted: break
            case .newerTrusted(let trusted): report("last accepted manifest is for the newer build \(trusted.build)")
            case .olderReplaced(let stored): report("an older state for build \(stored.build) was replaced during first trust")
            }
        }
        if let refusal = result.refusal { report("update checks off: \(refusal)") }
        return (result.trusted, result.refusal.map { $0.description })
    }

    func checkNow() {
        Task {
            guard await startUpdater() else {
                showAlert(title: "Updates are off", text: core?.updates.offReason ?? "Shisa could not verify the installed build.")
                return
            }
            Windows.activate()
            updater.checkForUpdates()
        }
    }

    @objc private func channelChanged() {
        refreshChannels()
        guard trusted != nil, !updater.sessionInProgress, installation == nil else { return }
        do {
            try resetUpdater()
        } catch {
            trusted = nil
            refreshChannels(error: error.localizedDescription)
        }
    }

    private func requestSwitch(to channel: ReleaseChannel) {
        Task {
            guard await startUpdater(), let own = Self.installed else {
                refreshChannels(error: core?.updates.offReason ?? "Shisa could not verify the installed build.")
                return
            }
            do {
                try store.requestSwitch(to: channel, own: own)
                checkChannel()
            } catch {
                refreshChannels(error: "\(error)")
            }
        }
    }

    private func cancelSwitch() {
        guard let own = Self.installed else { return }
        do {
            try store.cancelSwitch(own: own)
            checkChannel()
        } catch {
            refreshChannels(error: "\(error)")
        }
    }

    private func checkChannel(retry: Bool = false) {
        stagingRetry = stagingRetry || retry
        refreshChannels(checking: true)
        Task {
            guard await startUpdater() else {
                refreshChannels(error: core?.updates.offReason)
                return
            }
            if updater.sessionInProgress {
                recheckAfterCycle = true
            } else {
                do {
                    if installation == nil {
                        try resetUpdater()
                    }
                    updater.checkForUpdates()
                } catch {
                    trusted = nil
                    refreshChannels(error: error.localizedDescription)
                }
            }
        }
    }

    private func resetUpdater() throws {
        approvedUpdate = nil
        updater = makeUpdater()
        try updater.start()
    }

    private func makeUpdater() -> SPUUpdater {
        let driver = UpdateUserDriver(hostBundle: .main, delegate: nil)
        driver.updates = self
        return SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
    }

    private func refreshChannels(error: String? = nil, checking: Bool = false) {
        guard let model = core?.updates, let own = Self.installed, own.feeds != nil else { return }
        do {
            model.showChannels(try store.switchStatus(own: own), error: error, checking: checking)
        } catch {
            model.showChannels(model.channels, error: "\(error)", checking: checking)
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
        guard let installed = Self.installed, let feed = selection?.destination.url ?? Self.installedFeedURL else {
            return refuse("The installed build or update feed is invalid.", version: "-")
        }
        guard appcast.signingValidationStatus == .succeeded else { return refuse("The appcast signature is invalid.", version: "-") }
        if installed.feeds != nil {
            guard let selection, (try? store.selection(own: installed)) == selection else {
                return refuse(UpdateRefusal.requestChanged.description, version: "-")
            }
        }
        let groups = Dictionary(grouping: appcast.items, by: { Int($0.versionString) })
        if let duplicate = groups.first(where: { $0.value.count > 1 })?.value.first {
            return refuse("The appcast lists this build more than once.", version: duplicate.versionString)
        }
        let items = Dictionary(uniqueKeysWithValues: appcast.items.map { ($0.versionString, $0) })
        let choice = UpdateGate.choose(items: items.values.map(GateItem.init), installed: installed) { item in
            if let cached = decisions[item] { return cached }
            let decision: Result<AcceptedUpdate, UpdateRefusal>
            do {
                let keys = try Self.builtInKeys()
                decision = UpdateGate.decide(
                    item: item, installed: installed, trusted: selection?.trusted ?? trusted, recovery: keys.recovery,
                    fetcher: HTTPManifestFetcher(feed: feed), destination: selection?.destination)
            } catch {
                decision = .failure(.manifest(error as? ManifestError ?? .keys("\(error)")))
            }
            decisions[item] = decision
            return decision
        }
        switch choice {
        case .accepted(let item, let accepted, let skipped):
            for skip in skipped { report("gate: skipped build \(skip.item.version): \(skip.refusal)") }
            guard let chosen = items[item.version], Self.approvedPackageItem(chosen, installedFeed: feed) else {
                return refuse("The appcast item does not specify an approved installer package.", version: item.version)
            }
            report("GATE ACCEPTED build \(item.version) manifest \(accepted.manifest.hash)")
            return chosen
        case .refused(let item, let refusal, _):
            return refuse(refusal.description, version: item.version)
        case .nothing(let skipped):
            guard let newest = skipped.first else {
                report("gate: no appcast item newer than build \(installed.build)")
                return SUAppcastItem.empty()
            }
            return refuse("No release fits security epoch \(installed.epoch): \(newest.refusal)", version: newest.item.version)
        }
    }

    static func approvedPackageItem(_ item: SUAppcastItem, installedFeed: URL) -> Bool {
        guard item.installationType == "package", let url = item.fileURL, url.pathExtension == "pkg",
              item.deltaUpdates?.isEmpty != false, url.user == nil, url.password == nil else { return false }
        return url.scheme == "https" || (installedFeed.scheme == "http" && url.scheme == "http")
    }

    func refuse(_ reason: String, version: String) -> SUAppcastItem {
        report("GATE REFUSED build \(version): \(reason)")
        let text = "Build \(version): \(reason)"
        if !refusalsThisCycle.contains(text) { refusalsThisCycle.append(text) }
        return SUAppcastItem.empty()
    }

    private func abortAuthorization(_ error: any Error, item: SUAppcastItem) {
        let reason = (error as? UpdateRefusal)?.description ?? error.localizedDescription
        _ = refuse(reason, version: item.versionString)
        if let installation { try? store.releaseInstallation(installation, reason: reason) }
        approvedUpdate = nil
        cycleItem = nil
    }

    private func prepareInstallation(_ approval: ApprovedUpdate, own: InstalledBuild) throws {
        guard approval.selection == selection else { throw UpdateRefusal.requestChanged }
        if own.feeds != nil {
            guard let selection, try store.selection(own: own) == selection else { throw UpdateRefusal.requestChanged }
            if core != nil {
                if let installation {
                    guard approvedUpdate == approval, installation.build == approval.accepted.manifest.build else {
                        throw UpdateRefusal.requestChanged
                    }
                    try store.authorizeInstallation(installation, own: own)
                } else {
                    installation = try store.reserve(approval.accepted, selection: selection, own: own)
                    refreshChannels()
                }
            }
        } else if core != nil {
            guard let trusted, store.lastAccepted() == trusted else { throw UpdateRefusal.installedTrustChanged }
            try store.savePending(approval.accepted.manifest)
        }
    }

    private func authorizeInstallation(_ item: SUAppcastItem) throws {
        guard let own = Self.installed else { throw UpdateRefusal.notTrustedYet }
        guard let approvedUpdate, approvedUpdate.matches(item), approvedUpdate.selection == selection else {
            throw UpdateRefusal.requestChanged
        }
        if own.feeds != nil {
            guard let installation, installation.build == Int(item.versionString) else { throw UpdateRefusal.requestChanged }
            try store.authorizeInstallation(installation, own: own)
        } else {
            guard let trusted, store.lastAccepted() == trusted else { throw UpdateRefusal.installedTrustChanged }
            try store.savePending(approvedUpdate.accepted.manifest)
        }
    }

    fileprivate func showUpdate(_ item: SUAppcastItem, state: SPUUserUpdateState, reply: (SPUUserUpdateChoice) -> Void) -> Bool {
        guard cycleItem === item else {
            declineInstallation(at: state.stage, reply: reply)
            return false
        }
        return true
    }

    fileprivate func chooseInstallation(_ choice: SPUUserUpdateChoice, at stage: SPUUserUpdateStage,
                                        reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if choice == .skip, stage == .installing { installerStarted = false }
        guard choice == .install || (choice == .dismiss && stage == .installing) else { return reply(choice) }
        guard let item = cycleItem else {
            declineInstallation(at: stage, reply: reply)
            return
        }
        if choice == .install, stage == .installing, let core {
            installationApproval = Task {
                await core.updates.waitUntilFree()
                guard !Task.isCancelled else { return }
                installationApproval = nil
                guard cycleItem === item else {
                    declineInstallation(at: stage, reply: reply)
                    return
                }
                confirmInstallation(choice, item: item, at: stage, reply: reply)
            }
        } else {
            confirmInstallation(choice, item: item, at: stage, reply: reply)
        }
    }

    fileprivate func cancelInstallationApproval() {
        installationApproval?.cancel()
        installationApproval = nil
    }

    private func confirmInstallation(_ choice: SPUUserUpdateChoice, item: SUAppcastItem, at stage: SPUUserUpdateStage,
                                     reply: (SPUUserUpdateChoice) -> Void) {
        do {
            try authorizeInstallation(item)
            if choice == .dismiss { installerStarted = true }
            reply(choice)
        } catch {
            abortAuthorization(error, item: item)
            declineInstallation(at: stage, reply: reply)
        }
    }

    private func declineInstallation(at stage: SPUUserUpdateStage, reply: (SPUUserUpdateChoice) -> Void) {
        if stage == .installing {
            reply(.skip)
        } else {
            discardResumableUpdate = true
            reply(.dismiss)
        }
    }
}

@MainActor
private final class UpdateUserDriver: SPUStandardUserDriver {
    weak var updates: UpdateController?

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard let updates else { return reply(state.stage == .installing ? .skip : .dismiss) }
        guard updates.showUpdate(item, state: state, reply: reply) else { return }
        super.showUpdateFound(with: item, state: state) { [weak updates] choice in
            guard let updates else { return reply(state.stage == .installing ? .skip : .dismiss) }
            updates.chooseInstallation(choice, at: state.stage, reply: reply)
        }
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        super.showReady(toInstallAndRelaunch: { [weak updates] choice in
            guard let updates else { return reply(.skip) }
            updates.chooseInstallation(choice, at: .installing, reply: reply)
        })
    }

    override func dismissUpdateInstallation() {
        updates?.cancelInstallationApproval()
        super.dismissUpdateInstallation()
    }
}

extension GateItem {
    init(_ item: SUAppcastItem) {
        let enclosure = item.propertiesDictionary["enclosure"] as? [String: Any] ?? [:]
        self.init(version: item.versionString, edSignature: enclosure["sparkle:edSignature"] as? String, length: item.contentLength)
    }
}

extension UpdateController: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? {
        if let selection { return selection.destination.identity }
        if let own = Self.installed, let active = try? store.selection(own: own) { return active.destination.identity }
        return Self.installedFeedURL?.absoluteString
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        if appcast.signingValidationStatus != .succeeded { _ = refuse("The appcast signature is invalid.", version: "-") }
    }

    func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        gate(appcast)
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        let candidate = GateItem(item)
        guard let own = Self.installed, case .success(let accepted) = decisions[candidate], let url = item.fileURL else {
            throw updaterError(UpdateRefusal.requestChanged.description)
        }
        let approval = ApprovedUpdate(item: candidate, packageURL: url, selection: selection, accepted: accepted)
        do {
            guard approval.matches(item) else { throw UpdateRefusal.requestChanged }
            if core != nil, stagingRetry, selection?.destination.channel == .staging,
               let reason = HTTPManifestFetcher.packageAccessFailure(url: url) {
                throw updaterError("Shisa cannot reach the staging package. Check your network connection and retry. \(reason)")
            }
            try prepareInstallation(approval, own: own)
            approvedUpdate = approval
            cycleItem = item
        } catch {
            _ = refuse((error as? UpdateRefusal)?.description ?? error.localizedDescription, version: item.versionString)
            throw updaterError(refusalsThisCycle.last ?? "Shisa could not authorize the update.")
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        if cycleItem !== item {
            do {
                guard let own = Self.installed, let approvedUpdate, approvedUpdate.matches(item) else {
                    throw UpdateRefusal.requestChanged
                }
                try prepareInstallation(approvedUpdate, own: own)
                cycleItem = item
            } catch {
                abortAuthorization(error, item: item)
                return
            }
        }
        report("sparkle: valid update \(item.versionString)")
        foundVersion = item.displayVersionString
        probeOutcome = 0
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        report("sparkle: no update found: \(error.localizedDescription)")
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        do {
            try authorizeInstallation(item)
        } catch {
            abortAuthorization(error, item: item)
            request.url = URL(string: "about:blank")
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard let item = cycleItem else { return false }
        do {
            try authorizeInstallation(item)
            return true
        } catch {
            abortAuthorization(error, item: item)
            return false
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installerStarted = cycleItem === item
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        do {
            try authorizeInstallation(item)
            installerStarted = true
        } catch {
            abortAuthorization(error, item: item)
        }
        return false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        report("sparkle: aborted: \(error.localizedDescription)")
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        cancelInstallationApproval()
        let refusals = refusalsThisCycle
        let found = foundVersion
        let checked = selection
        let discard = discardResumableUpdate
        refusalsThisCycle = []
        foundVersion = nil
        decisions = [:]
        selection = nil
        stagingRetry = false
        cycleItem = nil
        discardResumableUpdate = false
        guard let core else {
            report("probe finished: \(refusals.isEmpty ? (probeOutcome == 0 ? "update accepted" : "no update") : "refused")")
            if !refusals.isEmpty || Self.checkFailure(error as NSError?) != nil { probeOutcome = 2 }
            NSApp.terminate(nil)
            return
        }
        let failure = Self.checkFailure(error as NSError?)
        let reason: String?
        if !refusals.isEmpty {
            reason = refusals.joined(separator: " ")
        } else if let failure, checked?.destination.channel == .staging {
            reason = "The staging update failed. Check your network connection and retry. \(failure)"
        } else {
            reason = failure.map { "The update failed. \($0)" }
        }
        if let installation, !installerStarted || reason != nil {
            try? store.releaseInstallation(installation, reason: reason)
            self.installation = nil
            installerStarted = false
        }
        if let checked {
            let status = reason ?? found.map { "Version \($0) is available." }
            try? store.updateSwitchReason(status, selection: checked)
        }
        core.updates.finishedCheck(Self.resultText(reason: reason, found: found, channel: checked?.request?.destination.channel))
        refreshChannels()
        if recheckAfterCycle {
            recheckAfterCycle = false
            checkChannel()
            return
        }
        if discard {
            do {
                try resetUpdater()
            } catch {
                trusted = nil
                refreshChannels(error: error.localizedDescription)
            }
        }
        guard !refusals.isEmpty, updateCheck == .updates || !shownRefusals.isSuperset(of: refusals), checked?.request == nil else { return }
        shownRefusals.formUnion(refusals)
        showAlert(title: "Shisa refused an update", text: refusals.joined(separator: "\n"))
    }

    static func checkFailure(_ error: NSError?) -> String? {
        guard let error, !(error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue)) else { return nil }
        return error.localizedDescription
    }

    static func resultText(reason: String?, found: String?, channel: ReleaseChannel?) -> String {
        if let reason { return reason }
        if let found { return "Version \(found) is available." }
        if let channel { return "Waiting for a newer \(channel.rawValue) build." }
        return "Shisa is up to date."
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        decisions = [:]
        selection = nil
        cycleItem = nil
        do {
            guard let own = Self.installed else { throw UpdateRefusal.notTrustedYet }
            if own.feeds != nil {
                let fresh = try store.selection(own: own)
                guard fresh.trusted == trusted else { throw UpdateRefusal.installedTrustChanged }
                selection = fresh
            }
            if let core {
                let reasons = core.updates.reasonsToWait(core.model.state)
                if !reasons.isEmpty { throw updaterError("The update must wait. \(reasons.joined(separator: ", ")).") }
            }
        } catch {
            throw updaterError((error as? UpdateRefusal)?.description ?? error.localizedDescription)
        }
    }

    private func updaterError(_ description: String) -> NSError {
        NSError(domain: BuildIdentity.current.app, code: 1, userInfo: [NSLocalizedDescriptionKey: description])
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
    let channel = installed.flatMap { try? store.switchStatus(own: $0) }
    if let channel {
        print("installed channel \(channel.installed.channel.rawValue)")
        print("requested channel \(channel.request?.destination.channel.rawValue ?? "none")")
        if let reason = channel.reason { print("channel status \(reason)") }
    }
    let feed = channel?.request?.destination.url ?? UpdateController.installedFeedURL
    print("feed \(feed?.absoluteString ?? "-")")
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
