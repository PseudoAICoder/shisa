import CryptoKit
import Foundation
import Testing
@testable import ShisaRelease

final class HandFixture {
    let fixture: Fixture
    let root: URL
    let sparkle = Curve25519.Signing.PrivateKey()
    var app: URL { root.appending(path: "Shisa.app") }
    var folder: URL { root.appending(path: "feed/manifests") }
    var update: HandUpdate {
        HandUpdate(app: InstalledApp(url: app), store: TrustStore(directory: root.appending(path: "state")), fetcher: FileManifestFetcher(folder: folder))
    }

    init() throws {
        fixture = try Fixture()
        root = FileManager.default.temporaryDirectory.appending(path: "shisa-hand-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func installApp(build: Int, epoch: Int = 1, keys: BuiltInKeys? = nil, sparkleKey: String? = nil) throws {
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleVersion": String(build), "ShisaSecurityEpoch": String(epoch),
            "SUPublicEDKey": sparkleKey ?? sparkle.publicKey.rawRepresentation.base64EncodedString(),
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        try (keys ?? fixture.builtIn).encoded().write(to: PackageCheck.keysURL(app: app))
    }

    func pkg(_ build: Int) -> URL { root.appending(path: "Shisa-\(build).pkg") }

    @discardableResult
    func release(
        build: Int, epoch: Int = 1, minEpoch: Int? = nil, prev: ReleaseManifest?, mergeWith: ReleaseManifest? = nil,
        signer: HybridSigner? = nil, publish: Bool = true
    ) throws -> ReleaseManifest {
        let contents = Data("pkg \(build) \(UUID().uuidString)".utf8)
        try contents.write(to: pkg(build))
        var unsigned = fixture.unsigned(build: build, epoch: epoch, prev: prev?.hash, pkg: contents)
        if let mergeWith { unsigned.parents.append(mergeWith.hash) }
        unsigned.minEpoch = minEpoch ?? epoch
        unsigned.edSignature = try sparkle.signature(for: contents).base64EncodedString()
        let manifest = try unsigned.signed(by: signer ?? fixture.key)
        if publish { try write(manifest) }
        return manifest
    }

    func write(_ manifest: ReleaseManifest) throws {
        try manifest.canonical.write(to: folder.appending(path: "build-\(manifest.build).json"))
        try manifest.canonical.write(to: folder.appending(path: "\(manifest.hash).json"))
    }
}

@Suite struct FileManifestFetcherTests {
    @Test func readsByBuildAndByHash() throws {
        let hand = try HandFixture()
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 12, prev: one)
        let fetcher = FileManifestFetcher(folder: hand.folder)
        #expect(fetcher.manifest(forBuild: "1") == .found(one.canonical))
        #expect(fetcher.manifest(forHash: one.hash) == .found(one.canonical))
        #expect(fetcher.manifest(forBuild: "2") == .notFound)
        #expect(fetcher.manifest(forHash: sha256Hex(Data())) == .notFound)
        #expect(try fetcher.builds() == [12, 1])
    }

    @Test func refusesNamesThatAreNotABuildOrAHash() throws {
        let fetcher = FileManifestFetcher(folder: try HandFixture().folder)
        #expect(fetcher.manifest(forBuild: "../x") == .failed("build ../x is not an integer"))
        #expect(fetcher.manifest(forHash: "../build-1") == .failed("../build-1 is not a SHA-256 hash"))
    }
}

@Suite struct HandUpdateTests {
    @Test func firstUpdateByHandTrustsTheInstalledBuildAndWritesThePendingManifest() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        let two = try hand.release(build: 2, prev: one)
        let prepared = try #require(hand.update.prepare(pkg: hand.pkg(2)).success)
        #expect(prepared.manifest == two)
        #expect(prepared.trust.events == [.firstTrust(hand.fixture.trusted(one))])
        #expect(hand.update.store.pending() == two.canonical)
        #expect(hand.update.store.lastAccepted() == hand.fixture.trusted(one))

        try hand.installApp(build: 2)
        let checked = try PackageCheck.verify(manifest: hand.update.store.pendingURL, pkg: hand.pkg(2), app: hand.app)
        #expect(checked == two)
        let committed = try #require(hand.update.commitInstalled(two).success)
        #expect(committed.events == [.pendingCommitted(hand.fixture.trusted(two))])
        #expect(hand.update.store.lastAccepted() == hand.fixture.trusted(two))
        #expect(hand.update.store.pending() == nil)
    }

    @Test func followsTheChainOverSkippedReleases() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        let two = try hand.release(build: 2, prev: one)
        let three = try hand.release(build: 3, prev: two)
        #expect(hand.update.prepare(pkg: hand.pkg(3)).success?.manifest == three)
    }

    @Test func stagesFromReleaseAndCommitsTheSameMergeFromEitherBranch() throws {
        let hand = try HandFixture()
        let root = try hand.release(build: 1, prev: nil)
        let main = try hand.release(build: 2, prev: root)
        let staging = try hand.release(build: 3, prev: root)
        let merge = try hand.release(build: 4, prev: main, mergeWith: staging)

        try hand.installApp(build: root.build)
        let preparedStaging = try #require(hand.update.prepare(pkg: hand.pkg(staging.build)).success)
        #expect(preparedStaging.manifest == staging)
        try hand.installApp(build: staging.build)
        _ = try #require(hand.update.commitInstalled(staging).success)

        for parent in [staging, main] {
            try hand.installApp(build: parent.build)
            try hand.update.store.saveLastAccepted(hand.fixture.trusted(parent))
            let prepared = try #require(hand.update.prepare(pkg: hand.pkg(merge.build)).success)
            #expect(prepared.manifest == merge)
            #expect(hand.update.store.lastAccepted() == hand.fixture.trusted(parent))

            try hand.installApp(build: merge.build)
            let checked = try PackageCheck.verify(manifest: hand.update.store.pendingURL, pkg: hand.pkg(merge.build), app: hand.app)
            _ = try #require(hand.update.commitInstalled(checked).success)
            #expect(hand.update.store.lastAccepted() == hand.fixture.trusted(merge))
        }
    }

    @Test func epochChangeByOne() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        let two = try hand.release(build: 2, epoch: 2, minEpoch: 1, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).success?.manifest == two)
    }

    @Test func refusesAPkgThatNoManifestNames() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one, publish: false)
        let digest = try sha256Hex(fileAt: hand.pkg(2))
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .noManifestForPkg(sha256: digest))
        #expect(hand.update.store.pending() == nil)
    }

    @Test func refusesAChangedPkg() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one)
        try Data("other".utf8).write(to: hand.pkg(2))
        guard case .noManifestForPkg = hand.update.prepare(pkg: hand.pkg(2)).failure else {
            Issue.record("expected noManifestForPkg")
            return
        }
    }

    @Test func refusesAnEdSignatureOfAnotherKey() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1, sparkleKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .edSignatureInvalid(build: 2))
    }

    @Test func refusesWithoutASparkleKey() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1, sparkleKey: "")
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .sparkleKey("SUPublicEDKey is not set"))
    }

    @Test func refusesPlaceholderKeys() throws {
        let hand = try HandFixture()
        let fixture = hand.fixture
        try hand.installApp(build: 1, keys: BuiltInKeys(manifest: fixture.key.publicKeys, recovery: fixture.recovery.publicKeys, placeholder: true))
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .keys("placeholder keys: this build cannot check release manifests"))
    }

    @Test func refusesAManifestSignedByAnotherKey() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one, signer: try SoftwareHybridKey())
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .gate(.manifest(.mldsaInvalid)))
        #expect(hand.update.store.pending() == nil)
    }

    @Test func refusesALowerOrEqualBuild() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 2)
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(1)).failure == .gate(.buildNotHigher(manifest: 1, installed: 2)))
    }

    @Test func refusesAnUpdateThatSkipsAnEpoch() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, epoch: 3, minEpoch: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .gate(.epochSkipped(manifest: 3, installed: 1)))
    }

    @Test func refusesAMinEpochAboveTheInstalledEpoch() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        try hand.release(build: 2, epoch: 2, minEpoch: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .gate(.minEpochAboveInstalled(minEpoch: 2, installed: 1)))
    }

    @Test func refusesAnotherHistory() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        let other = try hand.release(build: 1, prev: nil, publish: false)
        try other.canonical.write(to: hand.folder.appending(path: "\(other.hash).json"))
        try hand.release(build: 2, prev: other)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .gate(.chainEnds(steps: 1, lastAccepted: one.hash)))
    }

    @Test func refusesWhenTheInstalledBuildHasNoManifest() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil, publish: false)
        try hand.release(build: 2, prev: one)
        #expect(hand.update.prepare(pkg: hand.pkg(2)).failure == .trust(.manifestMissing(build: "1")))
    }

    @Test func refusesAMissingFolder() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        try FileManager.default.removeItem(at: hand.folder)
        guard case .folder = hand.update.establishTrust().failure else {
            Issue.record("expected a folder refusal")
            return
        }
    }

    @Test func commitRefusesWhenTheInstallDidNotChangeTheBuild() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        let two = try hand.release(build: 2, prev: one)
        _ = try #require(hand.update.prepare(pkg: hand.pkg(2)).success)
        #expect(hand.update.commitInstalled(two).failure == .notInstalled(expected: 2, installed: 1))
    }
}

@Suite struct HandFirstTrustTests {
    @Test func d7ByHandStoresTheStateWhereTheAppKeepsIt() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1)
        let one = try hand.release(build: 1, prev: nil)
        let trust = try #require(hand.update.establishTrust().success)
        #expect(trust.events == [.firstTrust(hand.fixture.trusted(one))])
        let appView = TrustStore(directory: hand.root.appending(path: "state"))
            .establish(own: InstalledBuild(build: 1, epoch: 1), keys: hand.fixture.builtIn, fetcher: hand.fixture.host)
        #expect(appView.events == [.alreadyTrusted(hand.fixture.trusted(one))])
        #expect(try #require(hand.update.establishTrust().success).events == [.alreadyTrusted(hand.fixture.trusted(one))])
    }

    @Test func trustInstalledReplacesAStateFromAnotherChainForAnOlderBuild() throws {
        let hand = try HandFixture()
        let oldChain = TrustedManifest(hash: sha256Hex(Data("test chain".utf8)), build: 3, keys: try SoftwareHybridKey().publicKeys)
        try hand.update.store.saveLastAccepted(oldChain)
        try hand.installApp(build: 4)
        let first = try hand.release(build: 4, prev: nil)
        let trust = try #require(hand.update.establishTrust().success)
        #expect(trust.events == [.olderReplaced(oldChain), .firstTrust(hand.fixture.trusted(first))])
        #expect(hand.update.store.lastAccepted() == hand.fixture.trusted(first))

        try hand.release(build: 5, prev: first)
        let prepared = try #require(hand.update.prepare(pkg: hand.pkg(5)).success)
        #expect(prepared.trust.events == [.alreadyTrusted(hand.fixture.trusted(first))])
    }

    @Test func d7ByHandRefusesAnotherEpochOrKey() throws {
        let hand = try HandFixture()
        try hand.installApp(build: 1, epoch: 2)
        try hand.release(build: 1, prev: nil)
        #expect(hand.update.establishTrust().failure == .trust(.notThisEpoch(manifest: 1, own: 2)))

        let other = try HandFixture()
        try other.installApp(build: 1)
        try other.release(build: 1, prev: nil, signer: try SoftwareHybridKey())
        #expect(other.update.establishTrust().failure == .trust(.manifest(.mldsaInvalid)))
        #expect(other.update.store.lastAccepted() == nil)
    }
}
