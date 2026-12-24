import CryptoKit
import Foundation
import Testing
@testable import ShisaRelease

private final class Channels {
    let fixture: Fixture
    let root = FileManager.default.temporaryDirectory.appending(path: "shisa-channels-\(UUID())")
    let production = "https://example.com/shisa/appcast.xml"
    let staging = "https://example.com/shisa/staging/appcast.xml"
    var store: TrustStore { TrustStore(directory: root.appending(path: "state")) }
    var pkg: URL { root.appending(path: "update.pkg") }
    var app: URL { root.appending(path: "Shisa.app") }
    var manifests: URL { root.appending(path: "manifests") }
    var host: MemoryHost { fixture.host }

    init() throws { fixture = try Fixture() }

    deinit { try? FileManager.default.removeItem(at: root) }

    func info(_ build: Int, _ channel: ReleaseChannel, legacy: Bool = false) -> [String: Any] {
        ["CFBundleVersion": String(build), "ShisaSecurityEpoch": "1", "ShisaReleaseChannel": channel.rawValue,
         "ShisaProductionFeedURL": production, "ShisaStagingFeedURL": staging, "SUFeedURL": channel == .production ? production : staging,
         "ShisaAllowLegacyManifest": legacy]
    }

    func installed(_ build: Int, _ channel: ReleaseChannel, legacy: Bool = false) throws -> InstalledBuild {
        try InstalledBuild(info: info(build, channel, legacy: legacy))
    }

    func release(_ build: Int, _ channel: ReleaseChannel, parents: [ReleaseManifest] = [], feedID: String? = nil,
                 pkg: Data? = nil, edSignature: String? = nil) throws -> ReleaseManifest {
        var raw = fixture.unsigned(build: build, prev: nil, pkg: pkg)
        raw.parents = parents.map(\.hash)
        raw.channel = channel
        raw.feedID = feedID ?? (channel == .production ? production : staging)
        if let edSignature { raw.edSignature = edSignature }
        let manifest = try fixture.signed(raw)
        host.publish(manifest)
        return manifest
    }

    func accept(_ manifest: ReleaseManifest, from own: InstalledBuild, selection: TrustStore.Selection) throws -> AcceptedUpdate {
        try decide(manifest, from: own, selection: selection).get()
    }

    func decide(_ manifest: ReleaseManifest, from own: InstalledBuild,
                selection: TrustStore.Selection) -> Result<AcceptedUpdate, UpdateRefusal> {
        UpdateGate.decide(item: fixture.item(for: manifest), installed: own, trusted: selection.trusted,
                          recovery: fixture.builtIn.recovery, fetcher: host, destination: selection.destination)
    }

    func establish(_ own: InstalledBuild) -> TrustedManifest? {
        store.establish(own: own, keys: fixture.builtIn, fetcher: host).trusted
    }

    func writeApp(build: Int, channel: ReleaseChannel, sparkle: Curve25519.Signing.PublicKey) throws {
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
        var metadata = info(build, channel)
        metadata["SUPublicEDKey"] = sparkle.rawRepresentation.base64EncodedString()
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try fixture.builtIn.encoded().write(to: PackageCheck.keysURL(app: app))
    }

    func publishLocally(_ releases: [ReleaseManifest]) throws {
        try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
        for release in releases {
            try release.canonical.write(to: manifests.appending(path: "build-\(release.build).json"))
            try release.canonical.write(to: manifests.appending(path: "\(release.hash).json"))
        }
    }
}

@Suite struct ChannelSwitchTests {
    @Test func signedChannelAndFeedCannotBeChangedIndependently() throws {
        let channels = try Channels()
        let release = try channels.release(100, .production)
        #expect(release.channel == .production)
        #expect(release.feedID == channels.production)
        #expect(throws: ManifestError.field("appcast URL for production")) {
            try release.replacing { $0["feed_id"] = .string("https://example.com/?key=example") }
        }
        #expect(throws: ManifestError.field("feed_id")) {
            try release.replacing { $0.removeValue(forKey: "feed_id") }
        }
        let changed = try release.replacing { $0["channel"] = .string("staging") }
        #expect(throws: ManifestError.mldsaInvalid) { try changed.verifySignatures(channels.fixture.builtIn.manifest) }
    }

    @Test func anApprovedURLComesFromTheMatchingSignedAppSettings() throws {
        let channels = try Channels()
        var info = channels.info(100, .production)
        info["SUFeedURL"] = channels.staging
        #expect(throws: ManifestError.field("SUFeedURL for production")) { try InstalledBuild(info: info) }
        info["SUFeedURL"] = channels.production
        info["ShisaStagingFeedURL"] = "http://example.com/staging/appcast.xml"
        #expect(throws: ManifestError.field("appcast URL for staging")) { try InstalledBuild(info: info) }
        info["ShisaBaseBundleIdentifier"] = "com.example.shisa"
        info["CFBundleIdentifier"] = "com.example.shisa.debug"
        #expect(try InstalledBuild(info: info).feeds?.staging.url.scheme == "http")
    }

    @Test func requestSurvivesRestartAndDoesNotAdvanceTheInstalledChannelUntilCommit() throws {
        let channels = try Channels()
        let production = try channels.installed(100, .production)
        let hundred = try channels.release(100, .production)
        let staging = try channels.release(101, .staging, parents: [hundred])
        let productionMerge = try channels.release(102, .production, parents: [hundred, staging])
        let skipped = try channels.release(103, .staging, parents: [staging, productionMerge])
        #expect(channels.establish(production)?.hash == hundred.hash)
        let regular = try channels.store.selection(own: production)
        #expect(channels.decide(staging, from: production, selection: regular).failure == .wrongFeed(channel: .production))
        try channels.store.requestSwitch(to: .staging, own: production)
        #expect(channels.establish(production)?.hash == hundred.hash)
        let switchSelection = try channels.store.selection(own: production)
        #expect(switchSelection.destination.channel == .staging)
        #expect(switchSelection.request?.baseHash == hundred.hash)
        #expect(channels.decide(productionMerge, from: production, selection: switchSelection).failure == .wrongFeed(channel: .staging))
        let accepted = try channels.accept(skipped, from: production, selection: switchSelection)
        let decision = try channels.store.reserve(accepted, selection: switchSelection, own: production)
        try channels.store.authorizeInstallation(decision, own: production)
        #expect(channels.store.lastAccepted()?.hash == hundred.hash)
        #expect(try channels.store.switchStatus(own: production).installed.channel == .production)
        #expect(throws: UpdateRefusal.updateInProgress) { try channels.store.cancelSwitch(own: production) }
        let stagingInstall = try channels.installed(103, .staging)
        channels.host.failure = "offline after install"
        #expect(channels.establish(stagingInstall)?.hash == skipped.hash)
        #expect(channels.store.lastAccepted()?.feed?.channel == .staging)
        #expect(try channels.store.switchStatus(own: stagingInstall).request == nil)
        #expect(channels.store.pending() == nil)

        channels.host.failure = nil
        let productionReturn = try channels.release(104, .production, parents: [productionMerge, skipped])
        let stagingSelection = try channels.store.selection(own: stagingInstall)
        #expect(channels.decide(productionReturn, from: stagingInstall, selection: stagingSelection).failure == .wrongFeed(channel: .staging))
        try channels.store.requestSwitch(to: .production, own: stagingInstall)
        let returnSelection = try channels.store.selection(own: stagingInstall)
        let returning = try channels.accept(productionReturn, from: stagingInstall, selection: returnSelection)
        _ = try channels.store.reserve(returning, selection: returnSelection, own: stagingInstall)
        #expect(channels.establish(try channels.installed(104, .production))?.hash == productionReturn.hash)
    }

    @Test func freshTrustAndCandidatesCheckTheFeedIdentity() throws {
        let channels = try Channels()
        let own = try channels.installed(100, .production)
        let fork = "https://fork.example.com/staging/appcast.xml"
        _ = try channels.release(100, .production, feedID: fork)
        #expect(channels.establish(own) == nil)
        #expect(UpdateGate.firstTrust(own: own, keys: channels.fixture.builtIn, fetcher: channels.host).failure == .wrongFeed(channel: .production))
    }

    @Test func aDifferentStagingForkAndUnboundCandidateAreRefused() throws {
        let channels = try Channels()
        let own = try channels.installed(100, .production)
        let hundred = try channels.release(100, .production)
        #expect(channels.establish(own)?.hash == hundred.hash)
        try channels.store.requestSwitch(to: .staging, own: own)
        let selection = try channels.store.selection(own: own)
        let foreign = try channels.release(101, .staging, parents: [hundred], feedID: "https://fork.example.com/staging/appcast.xml")
        let originalV2 = try channels.fixture.signed(channels.fixture.unsigned(build: 102, prev: hundred.hash))
        channels.host.publish(originalV2)
        for manifest in [foreign, originalV2] {
            #expect(channels.decide(manifest, from: own, selection: selection).failure == .wrongFeed(channel: .staging))
        }
    }

    @Test func aFailedInstallKeepsTheRequestAndCancelInvalidatesAnEarlierDecision() throws {
        let channels = try Channels()
        let own = try channels.installed(100, .production)
        let hundred = try channels.release(100, .production)
        let next = try channels.release(101, .staging, parents: [hundred])
        #expect(channels.establish(own)?.hash == hundred.hash)
        try channels.store.requestSwitch(to: .staging, own: own)
        let selection = try channels.store.selection(own: own)
        let accepted = try channels.accept(next, from: own, selection: selection)
        let decision = try channels.store.reserve(accepted, selection: selection, own: own)
        try channels.store.verifyInstaller(next.hash, previous: own)
        try channels.store.releaseInstallation(decision, reason: "The tester network is unavailable.")
        #expect(throws: UpdateRefusal.requestChanged) { try channels.store.verifyInstaller(next.hash, previous: own) }
        #expect(try channels.store.switchStatus(own: own).reason == "The tester network is unavailable.")
        #expect(channels.establish(own)?.hash == hundred.hash)
        try channels.store.cancelSwitch(own: own)
        try channels.store.requestSwitch(to: .staging, own: own)
        #expect(throws: UpdateRefusal.requestChanged) { try channels.store.reserve(accepted, selection: selection, own: own) }
        try channels.store.cancelSwitch(own: own)
        #expect(try channels.store.selection(own: own).destination.channel == .production)
    }

    @Test func dismissedDownloadCanReserveAgainForTheSameRequest() throws {
        let channels = try Channels()
        let own = try channels.installed(100, .production)
        let base = try channels.release(100, .production)
        let next = try channels.release(101, .staging, parents: [base])
        #expect(channels.establish(own)?.hash == base.hash)
        try channels.store.requestSwitch(to: .staging, own: own)
        let selection = try channels.store.selection(own: own)
        let accepted = try channels.accept(next, from: own, selection: selection)
        let dismissed = try channels.store.reserve(accepted, selection: selection, own: own)
        try channels.store.releaseInstallation(dismissed)
        #expect(channels.store.pending() == nil)

        let resumed = try channels.store.reserve(accepted, selection: selection, own: own)
        #expect(resumed.id != dismissed.id)
        #expect(channels.store.pending() == next.canonical)
        try channels.store.authorizeInstallation(resumed, own: own)
        #expect(throws: UpdateRefusal.requestChanged) {
            try channels.store.authorizeInstallation(dismissed, own: own)
        }
    }

    @Test func missingProofUsesTheOldAnchorAndTheExactSavedDecision() throws {
        let channels = try Channels()
        let base = try channels.installed(100, .production)
        let own = try channels.installed(101, .staging)
        let hundred = try channels.release(100, .production)
        let next = try channels.release(101, .staging, parents: [hundred])
        #expect(channels.establish(base)?.hash == hundred.hash)
        try channels.store.requestSwitch(to: .staging, own: base)
        let selection = try channels.store.selection(own: base)
        _ = try channels.store.reserve(channels.accept(next, from: base, selection: selection), selection: selection, own: base)
        try channels.store.removePending()
        channels.host.byBuild["101"] = nil
        #expect(channels.establish(own) == nil)
        #expect(channels.store.lastAccepted()?.hash == hundred.hash)
        _ = try channels.release(101, .staging)
        #expect(channels.establish(own) == nil)
        #expect(channels.store.lastAccepted()?.hash == hundred.hash)
        channels.host.publish(next)
        #expect(channels.establish(own)?.hash == next.hash)
    }

    @Test func originalV2TrustTransitionsToBoundProductionWhenTheProofPreservesTheChain() throws {
        let channels = try Channels()
        let fixture = channels.fixture
        let original = try fixture.signed(fixture.unsigned(build: 100, prev: nil))
        try channels.store.saveLastAccepted(fixture.trusted(original))
        let own = try channels.installed(101, .production)
        _ = try channels.release(101, .production)
        #expect(channels.establish(own) == nil)
        let next = try channels.release(101, .production, parents: [original])
        try channels.store.savePending(next)
        let contents = channels.app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let previous = ["CFBundleVersion": "100", "ShisaSecurityEpoch": "1", "SUFeedURL": channels.production]
        try PropertyListSerialization.data(fromPropertyList: previous, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try PackageCheck.verifyAuthorization(hash: next.hash, previousApp: channels.app, trustStore: channels.store,
                                             installerPID: ProcessInfo.processInfo.processIdentifier)
        #expect(channels.store.lastAccepted()?.hash == original.hash)
        channels.host.failure = "offline after install"
        #expect(channels.establish(own)?.hash == next.hash)
        #expect(channels.store.lastAccepted()?.feed?.identity == channels.production)
    }

    @Test func v1TransitionVerifiesTheOriginalSignaturesAndHash() throws {
        let channels = try Channels()
        let fixture = channels.fixture
        var fields = fixture.unsigned(build: 100, prev: nil).fields
        let legacy = "shisa/v1/release-manifest"
        fields["t"] = .string(legacy)
        fields["parents"] = nil
        fields["prev"] = .null
        let signed = try fixture.key.sign(CanonicalJSON.encode(.object(fields)), context: Data(legacy.utf8))
        fields["sig"] = signed.json
        let manifest = try ReleaseManifest(fields: fields)
        channels.host.publish(manifest)
        #expect(channels.establish(try channels.installed(100, .production)) == nil)
        let transition = try channels.installed(100, .production, legacy: true)
        #expect(channels.establish(transition)?.hash == sha256Hex(CanonicalJSON.encode(.object(fields))))
        let next = try channels.release(101, .staging, parents: [manifest])
        try channels.store.requestSwitch(to: .staging, own: transition)
        let selection = try channels.store.selection(own: transition)
        #expect(channels.decide(next, from: transition, selection: selection).success?.manifest == next)
    }

    @Test func aSharedInstallUsesEachUsersOwnSignedPathInBothDirections() throws {
        let channels = try Channels()
        let alice = channels.store
        let bob = TrustStore(directory: channels.root.appending(path: "bob"))
        let base = try channels.release(100, .production)
        let staging = try channels.release(101, .staging, parents: [base])
        let next = try channels.release(102, .production, parents: [base, staging])
        let start = try channels.installed(100, .production)
        let middle = try channels.installed(101, .staging)
        let end = try channels.installed(102, .production)
        let keys = channels.fixture.builtIn
        for user in [alice, bob] {
            #expect(user.establish(own: start, keys: keys, fetcher: channels.host).trusted?.hash == base.hash)
        }
        for (before, after, target) in [(start, middle, staging), (middle, end, next)] {
            let channel = try #require(target.channel)
            let previous = try bob.selection(own: before)
            #expect(channels.decide(target, from: before, selection: previous).failure == .wrongFeed(channel: previous.destination.channel))
            try alice.requestSwitch(to: channel, own: before)
            let selected = try alice.selection(own: before)
            let accepted = try channels.accept(target, from: before, selection: selected)
            _ = try alice.reserve(accepted, selection: selected, own: before)
            #expect(channels.establish(after)?.hash == target.hash)
            #expect(bob.lastAccepted() == previous.trusted)
            #expect(bob.establish(own: after, keys: keys, fetcher: channels.host).trusted?.hash == target.hash)
            #expect(try bob.selection(own: after).destination.channel == channel)
            #expect(try bob.switchStatus(own: after).request == nil)
            #expect(bob.establish(own: before, keys: keys, fetcher: channels.host).trusted == nil)
        }
    }

    @Test func sharedInstallKeepsTrustAndRequestUntilTheInstalledPathIsVerified() throws {
        let channels = try Channels()
        let sparkle = Curve25519.Signing.PrivateKey()
        let start = try channels.installed(100, .production)
        let base = try channels.release(100, .production)
        #expect(channels.establish(start)?.hash == base.hash)
        let request = try channels.store.requestSwitch(to: .staging, own: start)
        try channels.writeApp(build: 102, channel: .production, sparkle: sparkle.publicKey)
        let update = HandUpdate(app: InstalledApp(url: channels.app), store: channels.store,
                                fetcher: FileManifestFetcher(folder: channels.manifests))
        let fork = try channels.release(102, .production)
        try channels.publishLocally([fork])
        #expect(update.establishTrust().failure != nil)
        #expect(channels.store.lastAccepted()?.hash == base.hash)
        #expect(try channels.store.selection(own: start).request == request)
        let next = try channels.release(102, .production, parents: [base])
        try channels.publishLocally([next])
        let verified = try update.establishTrust().get()
        #expect(verified.trusted.hash == next.hash)
        #expect(verified.events == [.reconciled(verified.trusted)])
        #expect(try channels.store.selection(own: update.app.build()).request == nil)
    }

    @Test func divergentSharedChannelCannotReplaceTheOldAnchor() throws {
        let channels = try Channels()
        let base = try channels.release(100, .production)
        #expect(channels.establish(try channels.installed(100, .production))?.hash == base.hash)
        let own = try channels.installed(101, .staging)
        _ = try channels.release(101, .staging)
        #expect(channels.establish(own) == nil)
        _ = try channels.release(101, .staging, parents: [base], feedID: "https://fork.example.com/appcast.xml")
        #expect(channels.establish(own) == nil)
        #expect(channels.store.lastAccepted()?.hash == base.hash)
    }

    @Test func aRejectedLocalPackageDoesNotRequestOrChangeAChannelSwitch() throws {
        let channels = try Channels()
        let sparkle = Curve25519.Signing.PrivateKey()
        let own = try channels.installed(100, .production)
        let base = try channels.release(100, .production)
        let data = Data("valid production package".utf8)
        let next = try channels.release(101, .production, parents: [base], pkg: data,
                                        edSignature: sparkle.signature(for: data).base64EncodedString())
        try channels.publishLocally([base, next])
        try channels.writeApp(build: 100, channel: .production, sparkle: sparkle.publicKey)
        let update = HandUpdate(app: InstalledApp(url: channels.app), store: channels.store,
                                fetcher: FileManifestFetcher(folder: channels.manifests))
        #expect(update.prepare(pkg: channels.pkg, channel: .staging).failure != nil)
        #expect(try channels.store.selection(own: own).request == nil)
        try data.write(to: channels.pkg)
        #expect(update.prepare(pkg: channels.pkg, channel: .staging).failure == .gate(.wrongFeed(channel: .staging)))
        #expect(try channels.store.selection(own: own).destination.channel == .production)
        let request = try channels.store.requestSwitch(to: .staging, own: own)
        let selected = try channels.store.selection(own: own)
        try channels.store.updateSwitchReason("Retry later.", selection: selected)
        #expect(update.prepare(pkg: channels.pkg, channel: .staging).failure == .gate(.wrongFeed(channel: .staging)))
        let status = try channels.store.switchStatus(own: own)
        #expect(status.request == request)
        #expect(status.reason == "Retry later.")
        #expect(!status.updateInProgress)
        #expect(channels.store.pending() == nil)
    }

    @Test func offlineUpgradeUsesTheSharedRequestAndInstallerAuthorization() throws {
        let channels = try Channels()
        let sparkle = Curve25519.Signing.PrivateKey()
        let data = Data("fake package".utf8)
        let hundred = try channels.release(100, .production)
        let next = try channels.release(101, .staging, parents: [hundred], pkg: data,
                                        edSignature: sparkle.signature(for: data).base64EncodedString())
        try channels.publishLocally([hundred, next])
        try data.write(to: channels.pkg)
        try channels.writeApp(build: 100, channel: .production, sparkle: sparkle.publicKey)
        let update = HandUpdate(app: InstalledApp(url: channels.app), store: channels.store,
                                fetcher: FileManifestFetcher(folder: channels.manifests))
        #expect(update.prepare(pkg: channels.pkg).failure == .gate(.wrongFeed(channel: .production)))
        let installed = try channels.installed(100, .production)
        try FileManager.default.createDirectory(at: channels.store.pendingURL, withIntermediateDirectories: true)
        #expect(update.prepare(pkg: channels.pkg, channel: .staging).failure != nil)
        #expect(try channels.store.selection(own: installed).request == nil)
        try FileManager.default.removeItem(at: channels.store.pendingURL)
        let first = try update.prepare(pkg: channels.pkg, channel: .staging).get()
        let request = try #require(channels.store.selection(own: installed).request)
        try channels.store.releaseInstallation(#require(first.installation), reason: "Installation failed.")
        let prepared = try update.prepare(pkg: channels.pkg, channel: .staging).get()
        #expect(try channels.store.selection(own: installed).request == request)
        #expect(prepared.manifest == next)
        #expect(throws: PackageCheckFailure.self) {
            try PackageCheck.verifyAuthorization(hash: hundred.hash, previousApp: channels.app,
                                                 trustStore: channels.store, installerPID: ProcessInfo.processInfo.processIdentifier)
        }
        try PackageCheck.verifyAuthorization(hash: next.hash, previousApp: channels.app,
                                             trustStore: channels.store, installerPID: ProcessInfo.processInfo.processIdentifier)
        try channels.writeApp(build: 101, channel: .production, sparkle: sparkle.publicKey)
        #expect(throws: PackageCheckFailure.channel) {
            try PackageCheck.verify(manifest: channels.store.pendingURL, pkg: channels.pkg, app: channels.app)
        }
        try channels.writeApp(build: 101, channel: .staging, sparkle: sparkle.publicKey)
        #expect(try PackageCheck.verify(manifest: channels.store.pendingURL, pkg: channels.pkg, app: channels.app) == next)
        #expect(try update.commitInstalled(next).get().trusted.feed?.channel == .staging)
    }
}
