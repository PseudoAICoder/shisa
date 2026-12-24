import Foundation
import Testing
@testable import ShisaRelease

@Suite struct UpdateUpdateRefusalTests {
    let fixture: Fixture
    let chain: [ReleaseManifest]
    let installed = InstalledBuild(build: 1, epoch: 1)

    init() throws {
        fixture = try Fixture()
        chain = try fixture.chain(2)
    }

    var trusted: TrustedManifest { fixture.trusted(chain[0]) }

    func decide(_ manifest: ReleaseManifest, item: GateItem? = nil) -> UpdateRefusal? {
        fixture.host.byBuild[String(manifest.build)] = manifest.canonical
        return fixture.decide(item ?? fixture.item(for: chain[1]), installed: installed, trusted: trusted).failure
    }

    @Test func acceptsTheGoodManifest() throws {
        let accepted = try #require(fixture.decide(fixture.item(for: chain[1]), installed: installed, trusted: trusted).success)
        #expect(accepted.manifest == chain[1])
        #expect(accepted.keys == fixture.key.publicKeys)
    }

    @Test func s4case1MissingManifest() {
        fixture.host.byBuild["2"] = nil
        #expect(fixture.decide(fixture.item(for: chain[1]), installed: installed, trusted: trusted).failure == .manifestMissing(build: "2"))
    }

    @Test func s4case1HostUnreachable() {
        fixture.host.failure = "time-out"
        #expect(fixture.decide(fixture.item(for: chain[1]), installed: installed, trusted: trusted).failure
            == .manifestUnavailable(build: "2", reason: "time-out"))
    }

    @Test func s4case2ChangedMLDSA() throws {
        #expect(decide(try chain[1].replacingSignature { $0["mldsa"] = flipByte($0["mldsa"]) }) == .manifest(.mldsaInvalid))
    }

    @Test func s4case3ChangedECDSA() throws {
        #expect(decide(try chain[1].replacingSignature { $0["ecdsa"] = flipByte($0["ecdsa"]) }) == .manifest(.ecdsaInvalid))
    }

    @Test func s4case4RemovedSignatures() throws {
        #expect(decide(try chain[1].replacingSignature { $0.removeValue(forKey: "mldsa") }) == .manifest(.mldsaMissing))
        #expect(decide(try chain[1].replacingSignature { $0.removeValue(forKey: "ecdsa") }) == .manifest(.ecdsaMissing))
        #expect(decide(try chain[1].replacing { $0.removeValue(forKey: "sig") }) == .manifest(.signatureBlockMissing))
    }

    @Test func s4case5LowerBuild() throws {
        let lower = try fixture.signed(fixture.unsigned(build: 1, prev: chain[0].hash))
        #expect(decide(lower, item: GateItem(version: "1", edSignature: lower.edSignature, length: UInt64(lower.pkgSize)))
            == .buildNotHigher(manifest: 1, installed: 1))
        var zero = fixture.unsigned(build: 0, prev: chain[0].hash)
        zero.edSignature = chain[1].edSignature
        fixture.host.byBuild["2"] = try fixture.signed(zero).canonical
        #expect(fixture.decide(fixture.item(for: chain[1]), installed: installed, trusted: trusted).failure
            == .buildDiffersFromItem(manifest: 0, item: "2"))
    }

    @Test func s4case6LowerEpoch() throws {
        let lower = try fixture.signed(fixture.unsigned(build: 2, epoch: 0, prev: chain[0].hash))
        #expect(decide(lower) == .epochLower(manifest: 0, installed: 1))
    }

    @Test func minEpochAboveInstalled() throws {
        var raised = fixture.unsigned(build: 2, epoch: 2, prev: chain[0].hash)
        raised.minEpoch = 2
        let manifest = try fixture.signed(raised)
        #expect(decide(manifest, item: fixture.item(for: manifest)) == .minEpochAboveInstalled(minEpoch: 2, installed: 1))
    }

    @Test func anUpdateThatSkipsAnEpochChangeIsRefused() throws {
        var raised = fixture.unsigned(build: 2, epoch: 3, prev: chain[0].hash)
        raised.minEpoch = 1
        let manifest = try fixture.signed(raised)
        #expect(decide(manifest, item: fixture.item(for: manifest)) == .epochSkipped(manifest: 3, installed: 1))
    }

    @Test func epochChangeWithinMinEpochPasses() throws {
        var raised = fixture.unsigned(build: 2, epoch: 2, prev: chain[0].hash)
        raised.minEpoch = 1
        let manifest = try fixture.signed(raised)
        fixture.host.byBuild["2"] = manifest.canonical
        #expect(fixture.decide(fixture.item(for: manifest), installed: installed, trusted: trusted).success != nil)
    }

    @Test func s4case7UnknownPrev() throws {
        let unknown = sha256Hex(Data("not-the-chain".utf8))
        let manifest = try fixture.signed(fixture.unsigned(build: 2, prev: unknown))
        #expect(decide(manifest) == .chainManifestMissing(hash: unknown))
    }

    @Test func s4case7OtherSignedHistory() throws {
        let otherRoot = try fixture.signed(fixture.unsigned(build: 1, prev: nil, pkg: Data("other".utf8)))
        fixture.host.byHash[otherRoot.hash] = otherRoot.canonical
        let manifest = try fixture.signed(fixture.unsigned(build: 2, prev: otherRoot.hash))
        #expect(decide(manifest) == .chainEnds(steps: 1, lastAccepted: chain[0].hash))
    }

    @Test func s4case7HostSendsAnotherManifestForAHash() throws {
        let three = try fixture.chain(3)
        fixture.host.byHash[three[1].hash] = three[0].canonical
        let item = fixture.item(for: three[2])
        let result = fixture.decide(item, installed: installed, trusted: fixture.trusted(three[0]))
        #expect(result.failure == .chainHashMismatch(hash: three[1].hash))
    }

    @Test func chainLinkWithBadSignature() throws {
        let fresh = try Fixture()
        let one = try fresh.signed(fresh.unsigned(build: 1, prev: nil))
        let two = try fresh.unsigned(build: 2, prev: one.hash).signed(by: try SoftwareHybridKey())
        let three = try fresh.signed(fresh.unsigned(build: 3, prev: two.hash))
        fresh.host.publish(one)
        fresh.host.publish(two)
        fresh.host.publish(three)
        let result = fresh.decide(fresh.item(for: three), installed: installed, trusted: fresh.trusted(one))
        #expect(result.failure == .chainLinkInvalid(hash: two.hash, .mldsaInvalid))
    }

    @Test func chainLongerThanTheLimit() throws {
        let fresh = try Fixture()
        let all = try fresh.chain(UpdateGate.maxChainSteps + 3)
        let result = fresh.decide(fresh.item(for: all.last!), installed: installed, trusted: fresh.trusted(all[0]))
        #expect(result.failure == .chainTooLong(limit: UpdateGate.maxChainSteps))
    }

    @Test func s4case8EdSignatureDiffers() throws {
        var item = fixture.item(for: chain[1])
        item = GateItem(version: item.version, edSignature: "ed-1", length: item.length)
        #expect(decide(chain[1], item: item) == .edSignatureDiffers)
        #expect(decide(chain[1], item: GateItem(version: "2", edSignature: nil, length: item.length)) == .edSignatureDiffers)
    }

    @Test func sizeDiffers() {
        let item = GateItem(version: "2", edSignature: chain[1].edSignature, length: UInt64(chain[1].pkgSize + 1))
        #expect(decide(chain[1], item: item) == .sizeDiffers(manifest: chain[1].pkgSize, item: UInt64(chain[1].pkgSize + 1)))
    }

    @Test func noTrustedManifestYet() {
        #expect(fixture.decide(fixture.item(for: chain[1]), installed: installed, trusted: nil).failure == .notTrustedYet)
    }

    @Test func signedByAnotherKey() throws {
        let forged = try fixture.unsigned(build: 2, prev: chain[0].hash).signed(by: try SoftwareHybridKey())
        #expect(decide(forged) == .manifest(.mldsaInvalid))
    }

    @Test func refusalHasAReasonForTheUser() {
        #expect(UpdateRefusal.manifestMissing(build: "2").description == "the release manifest for build 2 is missing")
        #expect(UpdateRefusal.manifest(.ecdsaInvalid).description == "ECDSA P-256 signature invalid")
    }
}

@Suite struct UpdateGateChainTests {
    @Test func acceptsTwoStepsAndFetchesTheMiddleManifest() throws {
        let fixture = try Fixture()
        let chain = try fixture.chain(3)
        let result = fixture.decide(fixture.item(for: chain[2]), installed: InstalledBuild(build: 1, epoch: 1), trusted: fixture.trusted(chain[0]))
        #expect(result.success?.manifest == chain[2])
        #expect(fixture.host.requests == ["build-3", chain[1].hash])
    }

    @Test func rotationByTheCurrentKey() throws {
        let fixture = try Fixture()
        let one = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        let newKey = try SoftwareHybridKey()
        var rotating = fixture.unsigned(build: 2, prev: one.hash)
        rotating.nextKeys = try NextKeys.sign(keys: newKey.publicKeys, as: .current, with: fixture.key)
        let two = try rotating.signed(by: newKey)
        let three = try fixture.unsigned(build: 3, prev: two.hash).signed(by: newKey)
        [one, two, three].forEach(fixture.host.publish)
        let installed = InstalledBuild(build: 1, epoch: 1)
        let direct = fixture.decide(fixture.item(for: two), installed: installed, trusted: fixture.trusted(one))
        #expect(direct.success?.keys == newKey.publicKeys)
        let skipped = fixture.decide(fixture.item(for: three), installed: installed, trusted: fixture.trusted(one))
        #expect(skipped.success?.keys == newKey.publicKeys)
    }

    @Test func rotationByTheRecoveryKey() throws {
        let fixture = try Fixture()
        let one = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        let newKey = try SoftwareHybridKey()
        var rotating = fixture.unsigned(build: 2, prev: one.hash)
        rotating.nextKeys = try NextKeys.sign(keys: newKey.publicKeys, as: .recovery, with: fixture.recovery)
        let two = try rotating.signed(by: newKey)
        fixture.host.publish(two)
        let result = fixture.decide(fixture.item(for: two), installed: InstalledBuild(build: 1, epoch: 1), trusted: fixture.trusted(one))
        #expect(result.success?.keys == newKey.publicKeys)
    }

    @Test func rotationSignedByAnUnknownKeyIsRefused() throws {
        let fixture = try Fixture()
        let one = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        let attacker = try SoftwareHybridKey()
        for signer in [NextKeys.Signer.current, .recovery] {
            var rotating = fixture.unsigned(build: 2, prev: one.hash)
            rotating.nextKeys = try NextKeys.sign(keys: attacker.publicKeys, as: signer, with: attacker)
            let two = try rotating.signed(by: attacker)
            fixture.host.publish(two)
            let result = fixture.decide(fixture.item(for: two), installed: InstalledBuild(build: 1, epoch: 1), trusted: fixture.trusted(one))
            #expect(result.failure == .manifest(.nextKeys("\(signer.rawValue) key: ML-DSA-87 signature invalid")))
        }
    }

    @Test func nextKeysNeedsItsOwnContext() throws {
        let fixture = try Fixture()
        let newKey = try SoftwareHybridKey()
        let next = try NextKeys.sign(keys: newKey.publicKeys, as: .current, with: fixture.key)
        try next.verify(current: fixture.key.publicKeys, recovery: fixture.recovery.publicKeys)
        #expect(throws: ManifestError.self) { try next.verify(current: newKey.publicKeys, recovery: fixture.recovery.publicKeys) }
    }
}

@Suite struct UpdateGateMergeTests {
    let fixture: Fixture
    let root: ReleaseManifest
    let main: ReleaseManifest
    let staging: ReleaseManifest
    let merge: ReleaseManifest

    init() throws {
        fixture = try Fixture()
        root = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        main = try fixture.signed(fixture.unsigned(build: 2, prev: root.hash))
        staging = try fixture.signed(fixture.unsigned(build: 3, prev: root.hash))
        var unsigned = fixture.unsigned(build: 4, prev: nil)
        unsigned.parents = [main.hash, staging.hash]
        merge = try fixture.signed(unsigned)
        [root, main, staging, merge].forEach(fixture.host.publish)
    }

    func decide(_ update: ReleaseManifest, from accepted: ReleaseManifest) -> Result<AcceptedUpdate, UpdateRefusal> {
        fixture.decide(fixture.item(for: update), installed: InstalledBuild(build: accepted.build, epoch: accepted.epoch),
                       trusted: fixture.trusted(accepted))
    }

    @Test func bothTipsCommitTheSameMergeWithoutFetchingTheOtherParent() throws {
        for tip in [main, staging] {
            let accepted = try #require(decide(merge, from: tip).success)
            let committed = try UpdateGate.commitPending(
                accepted.manifest.canonical, own: InstalledBuild(build: merge.build, epoch: merge.epoch),
                keys: fixture.builtIn).get()
            #expect(committed == fixture.trusted(merge))
        }
        #expect(fixture.host.requests == ["build-4", "build-4"])
    }

    @Test func acceptsUpdatesFromThreeParentChains() throws {
        let third = try fixture.signed(fixture.unsigned(build: 4, prev: root.hash))
        var unsigned = fixture.unsigned(build: 5, prev: nil)
        unsigned.parents = [main.hash, staging.hash, third.hash]
        let candidate = try fixture.signed(unsigned)
        [third, candidate].forEach(fixture.host.publish)

        for parent in [main, staging, third] {
            #expect(decide(candidate, from: parent).success?.manifest == candidate)
        }
        fixture.host.byHash[main.hash] = nil
        fixture.host.byHash[staging.hash] = nil
        #expect(decide(candidate, from: root).success?.manifest == candidate)
    }

    @Test func directlyTrustedParentDoesNotUseTheFetchBudget() throws {
        var unsigned = fixture.unsigned(build: 5, prev: nil)
        unsigned.parents = (0..<UpdateGate.maxChainSteps).map { sha256Hex(Data("parent-\($0)".utf8)) }
        unsigned.parents.append(staging.hash)
        let candidate = try fixture.signed(unsigned)
        fixture.host.publish(candidate)

        #expect(decide(candidate, from: staging).success?.manifest == candidate)
        #expect(fixture.host.requests == ["build-5"])
    }

    @Test func laterReleaseCanCrossTheMergeFromEitherBranch() throws {
        let release = try fixture.signed(fixture.unsigned(build: 5, prev: merge.hash))
        fixture.host.publish(release)
        for trusted in [root, main, staging, merge] {
            #expect(decide(release, from: trusted).success?.manifest == release)
        }
    }

    @Test func missingOrMalformedFirstParentDoesNotBlockAValidAlternatePath() {
        for invalid in [nil, Data("invalid".utf8), staging.canonical] {
            fixture.host.byHash[main.hash] = invalid
            #expect(decide(merge, from: root).success?.manifest == merge)
        }
    }

    @Test func invalidFirstParentSignatureDoesNotBlockAValidAlternatePath() throws {
        let rogue = try fixture.unsigned(build: 2, prev: root.hash).signed(by: SoftwareHybridKey())
        var unsigned = fixture.unsigned(build: 4, prev: nil)
        unsigned.parents = [rogue.hash, staging.hash]
        let candidate = try fixture.signed(unsigned)
        [rogue, candidate].forEach(fixture.host.publish)
        #expect(decide(candidate, from: root).success?.manifest == candidate)
        fixture.host.byHash[staging.hash] = nil
        #expect(decide(candidate, from: root).failure == .chainLinkInvalid(hash: rogue.hash, .mldsaInvalid))
    }

    @Test func wrongMergeSignerIsRefusedOnBothPaths() throws {
        let rogue = try SoftwareHybridKey()
        var unsigned = fixture.unsigned(build: 4, prev: nil)
        unsigned.parents = [main.hash, staging.hash]
        let candidate = try unsigned.signed(by: rogue)
        fixture.host.publish(candidate)
        for tip in [main, staging] {
            #expect(decide(candidate, from: tip).failure == .manifest(.mldsaInvalid))
        }
    }

    @Test func bothPathsUseTheSameKeyAfterAStagingRotation() throws {
        let stagingKey = try SoftwareHybridKey()
        let stagingRoot = try fixture.unsigned(build: 3, prev: nil).signed(by: stagingKey)
        var bridge = fixture.unsigned(build: 4, prev: stagingRoot.hash)
        bridge.nextKeys = try NextKeys.sign(keys: fixture.key.publicKeys, as: .current, with: stagingKey)
        let stagingTip = try fixture.signed(bridge)
        var unsigned = fixture.unsigned(build: 5, prev: nil)
        unsigned.parents = [main.hash, stagingTip.hash]
        let candidate = try fixture.signed(unsigned)
        [stagingRoot, stagingTip, candidate].forEach(fixture.host.publish)
        let accepted = fixture.decide(
            fixture.item(for: candidate), installed: InstalledBuild(build: stagingRoot.build, epoch: stagingRoot.epoch),
            trusted: TrustedManifest(hash: stagingRoot.hash, build: stagingRoot.build, keys: stagingKey.publicKeys))
        #expect(accepted.success?.keys == fixture.key.publicKeys)
        #expect(decide(candidate, from: main).success?.keys == fixture.key.publicKeys)
    }

    @Test func refusesAParentWithAHigherBuild() throws {
        let higher = try fixture.signed(fixture.unsigned(build: 8, prev: root.hash))
        let candidate = try fixture.signed(fixture.unsigned(build: 7, prev: higher.hash))
        [higher, candidate].forEach(fixture.host.publish)
        #expect(decide(candidate, from: root).failure == .chainBuildNotLower(hash: higher.hash, parent: 8, child: 7))
    }

    @Test func findsTheShorterBranchBeforeTheFetchLimit() throws {
        var long = main
        for build in 5...(UpdateGate.maxChainSteps + 5) {
            long = try fixture.signed(fixture.unsigned(build: build, prev: long.hash))
            fixture.host.publish(long)
        }
        var unsigned = fixture.unsigned(build: long.build + 1, prev: nil)
        unsigned.parents = [long.hash, staging.hash]
        let candidate = try fixture.signed(unsigned)
        fixture.host.publish(candidate)
        #expect(decide(candidate, from: root).success?.manifest == candidate)
        #expect(fixture.host.requests == ["build-\(candidate.build)", long.hash, staging.hash])
    }

    @Test func doesNotFetchASharedMissingAncestorTwice() throws {
        let missing = sha256Hex(Data("missing".utf8))
        let first = try fixture.signed(fixture.unsigned(build: 2, prev: missing))
        let second = try fixture.signed(fixture.unsigned(build: 3, prev: missing))
        var unsigned = fixture.unsigned(build: 4, prev: nil)
        unsigned.parents = [first.hash, second.hash]
        let candidate = try fixture.signed(unsigned)
        [first, second, candidate].forEach(fixture.host.publish)
        #expect(decide(candidate, from: root).failure == .chainManifestMissing(hash: missing))
        #expect(fixture.host.requests == ["build-4", first.hash, second.hash, missing])
    }
}

@Suite struct FirstTrustTests {
    @Test func d7TrustsTheManifestOfTheOwnBuild() throws {
        let fixture = try Fixture()
        let chain = try fixture.chain(2)
        let result = UpdateGate.firstTrust(own: InstalledBuild(build: 2, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.success == TrustedManifest(hash: chain[1].hash, build: 2, keys: fixture.key.publicKeys))
    }

    @Test func d7RefusesWhenTheHostHasNoManifest() throws {
        let fixture = try Fixture()
        let result = UpdateGate.firstTrust(own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.failure == .manifestMissing(build: "1"))
    }

    @Test func d7RefusesAnotherBuildOrEpoch() throws {
        let fixture = try Fixture()
        let one = try fixture.signed(fixture.unsigned(build: 1, epoch: 2, prev: nil))
        fixture.host.byBuild["1"] = one.canonical
        fixture.host.byBuild["5"] = one.canonical
        #expect(UpdateGate.firstTrust(own: InstalledBuild(build: 5, epoch: 2), keys: fixture.builtIn, fetcher: fixture.host).failure
            == .notThisBuild(manifest: 1, own: 5))
        #expect(UpdateGate.firstTrust(own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host).failure
            == .notThisEpoch(manifest: 2, own: 1))
    }

    @Test func d7RefusesAManifestSignedByAnotherKey() throws {
        let fixture = try Fixture()
        fixture.host.publish(try fixture.unsigned(build: 1, prev: nil).signed(by: try SoftwareHybridKey()))
        #expect(UpdateGate.firstTrust(own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host).failure
            == .manifest(.mldsaInvalid))
    }

    @Test func anchoredCheckRefusesNextKeysForAnotherKey() throws {
        let fixture = try Fixture()
        let other = try SoftwareHybridKey()
        var rotating = fixture.unsigned(build: 1, prev: nil)
        rotating.nextKeys = try NextKeys.sign(keys: other.publicKeys, as: .current, with: fixture.key)
        fixture.host.publish(try rotating.signed(by: fixture.key))
        let refusal = UpdateGate.firstTrust(own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host).failure
        guard case .manifest(.nextKeys) = refusal else {
            Issue.record("expected a next_keys refusal, got \(String(describing: refusal))")
            return
        }
    }

    @Test func commitPendingNeedsThisBuild() throws {
        let fixture = try Fixture()
        let chain = try fixture.chain(2)
        #expect(UpdateGate.commitPending(chain[1].canonical, own: InstalledBuild(build: 2, epoch: 1), keys: fixture.builtIn).success?.hash
            == chain[1].hash)
        #expect(UpdateGate.commitPending(chain[1].canonical, own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn).failure
            == .notThisBuild(manifest: 2, own: 1))
        #expect(UpdateGate.commitPending(Data("{}".utf8), own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn).failure
            == .manifest(.field("t")))
    }
}

@Suite struct TrustStoreTests {
    let directory: URL
    let store: TrustStore

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "shisa-trust-\(UUID().uuidString)")
        store = TrustStore(directory: directory)
    }

    @Test func firstStartUsesD7AndThenKeepsTheState() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let chain = try fixture.chain(1)
        let own = InstalledBuild(build: 1, epoch: 1)
        let first = store.establish(own: own, keys: fixture.builtIn, fetcher: fixture.host)
        #expect(first.trusted?.hash == chain[0].hash)
        #expect(first.events == [.firstTrust(fixture.trusted(chain[0]))])
        fixture.host.byBuild = [:]
        let second = store.establish(own: own, keys: fixture.builtIn, fetcher: fixture.host)
        #expect(second.events == [.alreadyTrusted(fixture.trusted(chain[0]))])
    }

    @Test func d7ReplacesAStateForAnOlderBuildOfAnotherChain() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let oldKey = try SoftwareHybridKey()
        let oldChain = TrustedManifest(hash: sha256Hex(Data("test chain build 3".utf8)), build: 3, keys: oldKey.publicKeys)
        try store.saveLastAccepted(oldChain)
        let first = try fixture.signed(fixture.unsigned(build: 4, prev: nil))
        fixture.host.publish(first)
        let result = store.establish(own: InstalledBuild(build: 4, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.trusted == fixture.trusted(first))
        #expect(result.events == [.olderReplaced(oldChain), .firstTrust(fixture.trusted(first))])
        #expect(store.lastAccepted() == fixture.trusted(first))

        let next = try fixture.signed(fixture.unsigned(build: 5, prev: first.hash))
        fixture.host.publish(next)
        let accepted = fixture.decide(fixture.item(for: next), installed: InstalledBuild(build: 4, epoch: 1), trusted: try #require(result.trusted))
        #expect(accepted.success?.manifest == next)
        let oldNext = try fixture.unsigned(build: 5, prev: oldChain.hash).signed(by: oldKey)
        fixture.host.publish(oldNext)
        let refused = fixture.decide(fixture.item(for: oldNext), installed: InstalledBuild(build: 4, epoch: 1), trusted: try #require(result.trusted))
        #expect(refused.success == nil)
    }

    @Test func d7ReplacesAStateForAnOlderBuildOfTheSameChain() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let chain = try fixture.chain(3)
        try store.saveLastAccepted(fixture.trusted(chain[0]))
        let result = store.establish(own: InstalledBuild(build: 3, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.events == [.olderReplaced(fixture.trusted(chain[0])), .firstTrust(fixture.trusted(chain[2]))])
        #expect(store.lastAccepted() == fixture.trusted(chain[2]))
    }

    @Test func anOlderStateIsNotTrustedWhenTheOwnManifestFails() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let oldChain = TrustedManifest(hash: sha256Hex(Data("old".utf8)), build: 1, keys: try SoftwareHybridKey().publicKeys)
        try store.saveLastAccepted(oldChain)
        let own = InstalledBuild(build: 4, epoch: 1)
        let missing = store.establish(own: own, keys: fixture.builtIn, fetcher: fixture.host)
        #expect(missing.trusted == nil)
        #expect(missing.refusal == .manifestMissing(build: "4"))

        fixture.host.publish(try fixture.unsigned(build: 4, prev: nil).signed(by: try SoftwareHybridKey()))
        let forged = store.establish(own: own, keys: fixture.builtIn, fetcher: fixture.host)
        #expect(forged.trusted == nil)
        #expect(forged.refusal == .manifest(.mldsaInvalid))

        fixture.host.publish(try fixture.signed(fixture.unsigned(build: 4, epoch: 2, prev: nil)))
        let otherEpoch = store.establish(own: own, keys: fixture.builtIn, fetcher: fixture.host)
        #expect(otherEpoch.trusted == nil)
        #expect(otherEpoch.refusal == .notThisEpoch(manifest: 2, own: 1))
        #expect(store.lastAccepted() == oldChain)
    }

    @Test func aStateForANewerBuildIsKept() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let chain = try fixture.chain(3)
        try store.saveLastAccepted(fixture.trusted(chain[2]))
        let result = store.establish(own: InstalledBuild(build: 2, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.events == [.newerTrusted(fixture.trusted(chain[2]))])
        #expect(result.trusted == fixture.trusted(chain[2]))
    }

    @Test func newBuildCommitsThePendingManifest() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let chain = try fixture.chain(2)
        try store.saveLastAccepted(fixture.trusted(chain[0]))
        try store.savePending(chain[1])
        fixture.host.byBuild = [:]
        let result = store.establish(own: InstalledBuild(build: 2, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.events == [.pendingCommitted(fixture.trusted(chain[1]))])
        #expect(store.pending() == nil)
        #expect(store.lastAccepted() == fixture.trusted(chain[1]))
    }

    @Test func pendingForAnotherBuildStays() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let chain = try fixture.chain(2)
        try store.saveLastAccepted(fixture.trusted(chain[0]))
        try store.savePending(chain[1])
        let result = store.establish(own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.trusted == fixture.trusted(chain[0]))
        #expect(result.events.first == .pendingKept(.notThisBuild(manifest: 2, own: 1)))
        #expect(store.pending() == chain[1].canonical)
    }

    @Test func noManifestKeepsUpdatesOff() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try Fixture()
        let result = store.establish(own: InstalledBuild(build: 1, epoch: 1), keys: fixture.builtIn, fetcher: fixture.host)
        #expect(result.trusted == nil)
        #expect(result.refusal == .manifestMissing(build: "1"))
        #expect(store.lastAccepted() == nil)
    }

    @Test func storeUsesTheAppSupportFolder() {
        let store = TrustStore(appID: "tech.samma.apps.shisa", home: URL(fileURLWithPath: "/Users/x"))
        #expect(store.pendingURL.path == "/Users/x/Library/Application Support/tech.samma.apps.shisa/pending-manifest.json")
    }
}
