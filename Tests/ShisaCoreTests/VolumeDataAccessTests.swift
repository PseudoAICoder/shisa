import Testing
@testable import ShisaCore

@Suite struct VolumeDataAccessTests {
    private enum CacheError: Error {
        case rejected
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
