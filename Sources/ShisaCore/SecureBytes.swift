import Darwin
import Foundation

public enum SecureBytesError: Error, Equatable, Sendable {
    case allocationFailed
    case wiped
}

final class LockedMemoryBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var availableBytes: Int

    init(limit: Int) {
        availableBytes = limit
    }

    func reserve(_ length: Int) -> Bool {
        lock.withLock {
            guard length <= availableBytes else { return false }
            availableBytes -= length
            return true
        }
    }

    func release(_ length: Int) {
        lock.withLock { availableBytes += length }
    }
}

/// Plaintext held in page-aligned, `mlock`ed memory that is zeroed on `wipe()` and on release.
public final class SecureBytes: @unchecked Sendable {
    private static let budget = LockedMemoryBudget(limit: 57 * 1024 * 1024)
    private static let controlBudget = LockedMemoryBudget(limit: 7 * 1024 * 1024)

    package convenience init(controlCount count: Int) throws {
        try self.init(count: count, budget: count <= 65536 ? Self.controlBudget : Self.budget)
    }

    package convenience init(copyingForControl bytes: UnsafeRawBufferPointer) throws {
        try self.init(controlCount: bytes.count)
        try copy(from: bytes)
    }
    public let count: Int
    private var base: UnsafeMutableRawPointer?
    private let mappedLength: Int
    private let budget: LockedMemoryBudget
    private let lock = NSLock()

    public convenience init(count: Int) throws {
        try self.init(count: count, budget: Self.budget)
    }

    init(
        count: Int,
        budget: LockedMemoryBudget,
        lockMemory: (UnsafeRawPointer, Int) -> Int32 = mlock
    ) throws {
        let page = Int(getpagesize())
        let (rounded, overflow) = count.addingReportingOverflow(page - 1)
        guard count >= 0, !overflow else { throw SecureBytesError.allocationFailed }
        let length = max(page, rounded / page * page)
        guard budget.reserve(length) else { throw SecureBytesError.allocationFailed }
        guard let pointer = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              pointer != MAP_FAILED
        else {
            budget.release(length)
            throw SecureBytesError.allocationFailed
        }
        guard lockMemory(pointer, length) == 0 else {
            _ = memset_s(pointer, length, 0, length)
            munmap(pointer, length)
            budget.release(length)
            throw SecureBytesError.allocationFailed
        }
        self.base = pointer
        self.mappedLength = length
        self.count = count
        self.budget = budget
    }

    public convenience init(copying bytes: UnsafeRawBufferPointer) throws {
        try self.init(count: bytes.count)
        try copy(from: bytes)
    }

    /// Copies `data` into locked memory. Zeroes and clears `data` even if initialization fails.
    public convenience init(consuming data: inout Data) throws {
        try self.init(consuming: &data, budget: Self.budget)
    }

    convenience init(
        consuming data: inout Data,
        budget: LockedMemoryBudget,
        lockMemory: (UnsafeRawPointer, Int) -> Int32 = mlock
    ) throws {
        defer { data.zeroAndClear() }
        try self.init(count: data.count, budget: budget, lockMemory: lockMemory)
        try data.withUnsafeBytes { try copy(from: $0) }
    }

    private func copy(from bytes: UnsafeRawBufferPointer) throws {
        guard let source = bytes.baseAddress, !bytes.isEmpty else { return }
        try withUnsafeMutableBytes { buffer in
            buffer.copyMemory(from: UnsafeRawBufferPointer(start: source, count: bytes.count))
        }
    }

    deinit {
        wipe()
    }

    public var wiped: Bool {
        lock.withLock { base == nil }
    }

    /// Zeroes and unmaps the locked memory. Later reads throw `SecureBytesError.wiped`.
    public func wipe() {
        lock.withLock {
            guard let base else { return }
            _ = memset_s(base, mappedLength, 0, mappedLength)
            munmap(base, mappedLength)
            self.base = nil
            budget.release(mappedLength)
        }
    }

    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) throws -> R {
        try lock.withLock {
            guard let base else { throw SecureBytesError.wiped }
            return try body(UnsafeRawBufferPointer(start: base, count: count))
        }
    }

    public func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) throws -> R {
        try lock.withLock {
            guard let base else { throw SecureBytesError.wiped }
            return try body(UnsafeMutableRawBufferPointer(start: base, count: count))
        }
    }
}

extension Data {
    package mutating func zeroAndClear() {
        withUnsafeMutableBytes { buffer in
            if let pointer = buffer.baseAddress, buffer.count > 0 {
                _ = memset_s(pointer, buffer.count, 0, buffer.count)
            }
        }
        self = Data()
    }
}
