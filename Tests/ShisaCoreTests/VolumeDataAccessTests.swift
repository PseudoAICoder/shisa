import Foundation
import Testing
@testable import ShisaCore

@Suite struct VolumeDataAccessTests {
    private enum CacheError: Error {
        case rejected
    }

    @Test(arguments: [false, true])
    func sameGrantPreservesPendingReadOnlyWithoutAClose(close: Bool) throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let grant = UUID()
        #expect(item.beginOpen()?.finish(grant: grant) == true)
        let read = try #require(item.beginRequest())
        if close { volume.invalidate([item]) }
        #expect(item.beginOpen()?.finish(grant: grant) == true)
        #expect(read.complete { true } == (close ? nil : true))
    }

    @Test(arguments: [false, true])
    func concurrentOpensCanShareOnlyTheCurrentGeneration(same: Bool) throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let first = try #require(item.beginOpen())
        let second = try #require(item.beginOpen())
        let grant = UUID()
        #expect(second.finish(grant: grant))
        let read = try #require(item.beginRequest())
        #expect(first.finish(grant: same ? grant : UUID()) == same)
        #expect(read.complete { true } == true)
    }

    @Test func boundedRevocationHistoryCancelsOnlyPendingOpens() throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let current = UUID()
        #expect(item.beginOpen()?.finish(grant: current) == true)
        let read = try #require(item.beginRequest())
        let pending = try #require(item.beginOpen())
        for _ in 0..<256 { #expect(!item.revoke([UUID()])) }
        let overlapping = try #require(item.beginOpen())
        #expect(!item.revoke([UUID()]))
        #expect(!pending.finish(grant: UUID()))
        #expect(!overlapping.finish(grant: UUID()))
        #expect(read.complete { true } == true)
        #expect(item.beginOpen()?.finish(grant: current) == true)
    }

    @Test func expiryOfAnOlderGrantDoesNotRevokeARenewedRead() throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let old = UUID()
        let renewed = UUID()
        #expect(item.beginOpen()?.finish(grant: old) == true)
        let oldRead = try #require(item.beginRequest())
        #expect(item.beginOpen()?.finish(grant: renewed) == true)
        let read = try #require(item.beginRequest())
        #expect(!item.revoke([old]))
        #expect(oldRead.complete { true } == nil)
        #expect(read.grant == renewed)
        #expect(read.complete { true } == true)
        #expect(item.revoke([renewed]))
        #expect(read.complete { true } == nil)
    }

    @Test func expiryDuringOpenOnlyRejectsTheExpiredGeneration() throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let old = UUID()
        let opening = try #require(item.beginOpen())
        #expect(!item.revoke([old]))
        #expect(!opening.finish(grant: old))
        let renewed = try #require(item.beginOpen())
        #expect(!item.revoke([old]))
        #expect(renewed.finish(grant: UUID()))
    }

    @Test func grantEndInvalidatesOnlyRequestsForItsItems() throws {
        let volume = VolumeDataAccess()
        let granted = VolumeDataAccess.Item(volume: volume)
        let other = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let oldGrant = try #require(granted.beginRequest())
        let otherGrant = try #require(other.beginRequest())

        volume.invalidate([granted])

        let completed = oldGrant.complete {
            Issue.record("completed after grant end")
            return true
        }
        #expect(completed == nil)
        #expect(otherGrant.complete { true } == true)
        let newRequest = try #require(granted.beginRequest())
        #expect(newRequest.complete { true } == true)
    }

    @Test func connectionLossAndDeactivationInvalidateRequests() throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let beforeLoss = try #require(item.beginRequest())

        volume.invalidateAll()

        #expect(beforeLoss.complete { true } == nil)
        let beforeDeactivation = try #require(item.beginRequest())
        volume.deactivate()
        #expect(item.beginRequest() == nil)
        #expect(volume.activate())
        #expect(beforeDeactivation.complete { true } == nil)
    }

    @Test func downgradeFailureDeniesNewRequestsAndPendingCompletions() throws {
        let volume = VolumeDataAccess()
        let item = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let pending = try #require(item.beginRequest())

        let error = volume.applyCacheChange {
            #expect(pending.complete { true } == true)
            return CacheError.rejected
        }

        #expect(error as? CacheError == .rejected)
        #expect(pending.complete { true } == nil)
        #expect(item.beginRequest() == nil)
        volume.deactivate()
        #expect(!volume.activate())
    }

    @Test func revokeFailureDeniesRequestsForOtherItems() throws {
        let volume = VolumeDataAccess()
        let revoked = VolumeDataAccess.Item(volume: volume)
        let other = VolumeDataAccess.Item(volume: volume)
        #expect(volume.activate())
        let pending = try #require(other.beginRequest())
        volume.invalidate([revoked])

        let error = volume.applyCacheChange { CacheError.rejected }

        #expect(error as? CacheError == .rejected)
        #expect(pending.complete { true } == nil)
        #expect(other.beginRequest() == nil)
    }
}
