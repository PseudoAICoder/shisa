import Darwin
import Foundation
import Testing
@testable import ShisaCore

@Suite struct SecureBytesTests {
    private let pageSize = Int(getpagesize())

    @Test func rejectsInvalidCounts() {
        #expect(throws: SecureBytesError.allocationFailed) { try SecureBytes(count: -1) }
        #expect(throws: SecureBytesError.allocationFailed) { try SecureBytes(count: Int.max) }
    }

    @Test func lockFailureClearsInputAndReturnsReservation() throws {
        let budget = LockedMemoryBudget(limit: pageSize)
        var data = Data([0xA5])
        #expect(throws: SecureBytesError.allocationFailed) {
            try SecureBytes(consuming: &data, budget: budget) { address, length in
                #expect(length == pageSize)
                #expect(address.load(as: UInt8.self) == 0)
                return -1
            }
        }
        #expect(data.isEmpty)

        data = Data([0xA5])
        let buffer = try SecureBytes(consuming: &data, budget: budget)
        #expect(data.isEmpty)
        #expect(try buffer.withUnsafeBytes { $0[0] } == 0xA5)
    }

    @Test func exhaustionClearsInputAndWipeReturnsReservationOnce() throws {
        let budget = LockedMemoryBudget(limit: pageSize * 2)
        let buffer = try SecureBytes(count: pageSize + 1, budget: budget)

        var data = Data([0xA5])
        #expect(throws: SecureBytesError.allocationFailed) {
            try SecureBytes(consuming: &data, budget: budget) { _, _ in
                Issue.record("An exhausted reservation must fail before locking memory.")
                return -1
            }
        }
        #expect(data.isEmpty)

        buffer.wipe()
        let replacement = try SecureBytes(count: pageSize * 2, budget: budget)
        buffer.wipe()
        #expect(buffer.wiped)
        #expect(throws: SecureBytesError.wiped) { try buffer.withUnsafeBytes { _ in } }
        #expect(throws: SecureBytesError.wiped) { try buffer.withUnsafeMutableBytes { _ in } }
        withExtendedLifetime(replacement) { () -> Void in
            #expect(throws: SecureBytesError.allocationFailed) { _ = try SecureBytes(count: 0, budget: budget) }
        }
    }

    @Test func concurrentAllocationsShareBudget() async throws {
        let budget = LockedMemoryBudget(limit: pageSize * 4)
        var buffers = await withTaskGroup(of: SecureBytes?.self) { group in
            for _ in 0..<32 {
                group.addTask { try? SecureBytes(count: 1, budget: budget) }
            }
            return await group.reduce(into: [SecureBytes]()) { buffers, buffer in
                if let buffer { buffers.append(buffer) }
            }
        }
        #expect(buffers.count == 4)
        #expect(throws: SecureBytesError.allocationFailed) { try SecureBytes(count: 1, budget: budget) }

        buffers.removeAll()
        let replacement = try SecureBytes(count: pageSize * 4, budget: budget)
        #expect(replacement.count == pageSize * 4)
    }
}

extension SecureBytesTests {
    @Test func controlSlotsAreBoundedAndWipedBeforeReuse() async throws {
        _ = try await #require(processExitsWith: .exitCode(0)) {
            try MemoryStartup.prepareForDaemon()
            let connections = [CallerRole.cli, .app].reduce(0) { $0 + $1.rules.limits.maxConnections + 1 }
            let buffers = try (0..<(connections * 3)).map { _ in try SecureBytes(controlCount: 128) }
            guard (try? SecureBytes(controlCount: 1)) == nil else { exit(2) }
            _ = try buffers[0].withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0xA5) }
            buffers[0].wipe()
            buffers[0].wipe()
            let reused = try SecureBytes(controlCount: 128)
            guard try reused.withUnsafeBytes({ $0.allSatisfy { $0 == 0 } }),
                  (try? SecureBytes(controlCount: 1)) == nil else { exit(3) }
            withExtendedLifetime((buffers, reused)) { exit(0) }
        }
    }

    @Test func controlReserveCoversBothRolesAndTheirLockSlots() async throws {
        _ = try await #require(processExitsWith: .exitCode(0)) {
            try MemoryStartup.prepareForDaemon()
            var buffers = [SecureBytes]()
            for _ in 0..<66 {
                buffers.append(try SecureBytes(controlCount: 32))
                buffers.append(try SecureBytes(controlCount: 32))
                buffers.append(try SecureBytes(controlCount: 65536))
            }
            guard buffers.count == 198 else { exit(1) }
            buffers.forEach { $0.wipe() }
            exit(0)
        }
    }
}
