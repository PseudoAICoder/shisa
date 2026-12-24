import Foundation
import Testing
@testable import ShisaRelease

@Suite struct GateChoiceTests {
    let fixture: Fixture
    let one: ReleaseManifest
    let installed = InstalledBuild(build: 1, epoch: 1)

    init() throws {
        fixture = try Fixture()
        one = try fixture.signed(fixture.unsigned(build: 1, prev: nil))
        fixture.host.publish(one)
    }

    func release(build: Int, epoch: Int, minEpoch: Int, prev: ReleaseManifest, signer: HybridSigner? = nil) throws -> ReleaseManifest {
        var unsigned = fixture.unsigned(build: build, epoch: epoch, prev: prev.hash)
        unsigned.minEpoch = minEpoch
        let manifest = try unsigned.signed(by: signer ?? fixture.key)
        fixture.host.publish(manifest)
        return manifest
    }

    func choose(_ manifests: [ReleaseManifest], decided: inout [String]) -> GateChoice {
        let items = manifests.map(fixture.item(for:))
        var order: [String] = []
        let choice = UpdateGate.choose(items: items, installed: installed) { item in
            order.append(item.version)
            return fixture.decide(item, installed: installed, trusted: fixture.trusted(one))
        }
        decided = order
        return choice
    }

    @Test func skipsToTheNewestReleaseOfTheNextEpoch() throws {
        let bridge = try release(build: 2, epoch: 2, minEpoch: 1, prev: one)
        let next = try release(build: 3, epoch: 2, minEpoch: 1, prev: bridge)
        let third = try release(build: 4, epoch: 3, minEpoch: 2, prev: next)
        var decided: [String] = []
        let choice = choose([bridge, third, next], decided: &decided)
        guard case .accepted(let item, let accepted, let skipped) = choice else {
            Issue.record("expected an accepted item, got \(choice)")
            return
        }
        #expect(item.version == "3")
        #expect(accepted.manifest == next)
        #expect(skipped == [SkippedItem(item: fixture.item(for: third), refusal: .epochSkipped(manifest: 3, installed: 1))])
        #expect(decided == ["4", "3"])
    }

    @Test func stagingFeedOffersItsEpochBridgeBeforeTheMerge() throws {
        let staging = try release(build: 2, epoch: 1, minEpoch: 1, prev: one)
        let main = try release(build: 3, epoch: 2, minEpoch: 1, prev: one)
        let bridge = try release(build: 4, epoch: 2, minEpoch: 1, prev: staging)
        var unsigned = fixture.unsigned(build: 5, epoch: 3, prev: nil)
        unsigned.minEpoch = 2
        unsigned.parents = [main.hash, bridge.hash]
        let merge = try fixture.signed(unsigned)
        fixture.host.publish(merge)

        let bridgeItem = fixture.item(for: bridge)
        let mergeItem = fixture.item(for: merge)
        let items = [bridgeItem, mergeItem]
        let fallback = UpdateGate.choose(items: items, installed: InstalledBuild(build: 2, epoch: 1)) {
            fixture.decide($0, installed: InstalledBuild(build: 2, epoch: 1), trusted: fixture.trusted(staging))
        }
        #expect(fallback == .accepted(
            item: bridgeItem, AcceptedUpdate(manifest: bridge, keys: fixture.key.publicKeys),
            skipped: [SkippedItem(item: mergeItem, refusal: .epochSkipped(manifest: 3, installed: 1))]))

        let next = UpdateGate.choose(items: items, installed: InstalledBuild(build: 4, epoch: 2)) {
            fixture.decide($0, installed: InstalledBuild(build: 4, epoch: 2), trusted: fixture.trusted(bridge))
        }
        #expect(next == .accepted(item: mergeItem, AcceptedUpdate(manifest: merge, keys: fixture.key.publicKeys), skipped: []))
    }

    @Test func minEpochAboveTheInstalledEpochIsSkipped() throws {
        let bridge = try release(build: 2, epoch: 2, minEpoch: 1, prev: one)
        let later = try release(build: 3, epoch: 2, minEpoch: 2, prev: bridge)
        var decided: [String] = []
        guard case .accepted(let item, _, let skipped) = choose([bridge, later], decided: &decided) else {
            Issue.record("expected an accepted item")
            return
        }
        #expect(item.version == "2")
        #expect(skipped.map(\.refusal) == [.minEpochAboveInstalled(minEpoch: 2, installed: 1)])
    }

    @Test func aBadNewestReleaseIsNotHiddenByAnOlderOne() throws {
        let good = try release(build: 2, epoch: 1, minEpoch: 1, prev: one)
        let forged = try release(build: 3, epoch: 1, minEpoch: 1, prev: good, signer: try SoftwareHybridKey())
        var decided: [String] = []
        let choice = choose([good, forged], decided: &decided)
        #expect(choice == .refused(item: fixture.item(for: forged), .manifest(.mldsaInvalid), skipped: []))
        #expect(decided == ["3"])
    }

    @Test func aForgedReleaseWithATooNewEpochIsRefusedNotSkipped() throws {
        let good = try release(build: 2, epoch: 1, minEpoch: 1, prev: one)
        let forged = try release(build: 3, epoch: 3, minEpoch: 2, prev: good, signer: try SoftwareHybridKey())
        var decided: [String] = []
        let choice = choose([good, forged], decided: &decided)
        #expect(choice == .refused(item: fixture.item(for: forged), .manifest(.mldsaInvalid), skipped: []))
    }

    @Test func aTooNewEpochWithAWrongSizeIsRefused() throws {
        let good = try release(build: 2, epoch: 1, minEpoch: 1, prev: one)
        let far = try release(build: 3, epoch: 3, minEpoch: 2, prev: good)
        let item = GateItem(version: "3", edSignature: far.edSignature, length: UInt64(far.pkgSize + 1))
        let choice = UpdateGate.choose(items: [fixture.item(for: good), item], installed: installed) {
            fixture.decide($0, installed: installed, trusted: fixture.trusted(one))
        }
        #expect(choice == .refused(item: item, .sizeDiffers(manifest: far.pkgSize, item: UInt64(far.pkgSize + 1)), skipped: []))
    }

    @Test func nothingAcceptable() throws {
        let two = try release(build: 2, epoch: 3, minEpoch: 2, prev: one)
        let three = try release(build: 3, epoch: 3, minEpoch: 3, prev: two)
        var decided: [String] = []
        let choice = choose([two, three], decided: &decided)
        #expect(choice == .nothing(skipped: [
            SkippedItem(item: fixture.item(for: three), refusal: .epochSkipped(manifest: 3, installed: 1)),
            SkippedItem(item: fixture.item(for: two), refusal: .epochSkipped(manifest: 3, installed: 1)),
        ]))
        #expect(decided == ["3", "2"])
    }

    @Test func itemsAtOrBelowTheInstalledBuildAndOtherVersionsAreNotDecided() {
        let items = ["1", "0", "x"].map { GateItem(version: $0, edSignature: nil, length: 0) }
        var decided: [String] = []
        let choice = UpdateGate.choose(items: items, installed: installed) { item in
            decided.append(item.version)
            return .failure(.notTrustedYet)
        }
        #expect(choice == .nothing(skipped: []))
        #expect(decided.isEmpty)
    }

    @Test func onlyTooNewEpochsAreSkippable() {
        #expect(UpdateRefusal.epochSkipped(manifest: 3, installed: 1).isEpochTooNew)
        #expect(UpdateRefusal.minEpochAboveInstalled(minEpoch: 2, installed: 1).isEpochTooNew)
        #expect(!UpdateRefusal.epochLower(manifest: 0, installed: 1).isEpochTooNew)
        #expect(!UpdateRefusal.manifestMissing(build: "2").isEpochTooNew)
        #expect(!UpdateRefusal.chainManifestMissing(hash: "x").isEpochTooNew)
    }
}
