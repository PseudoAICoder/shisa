import Darwin
import Foundation

public enum SecureBytesError: Error, Equatable, Sendable {
    case allocationFailed
    case wiped
}

/// Plaintext held in page-aligned, `mlock`ed memory that is zeroed on `wipe()` and on release.
public final class SecureBytes: @unchecked Sendable {
    public let count: Int
    private let base: UnsafeMutableRawPointer
    private let mappedLength: Int
    private var locked: Bool
    private let lock = NSLock()
    private var isWiped = false

    public init(count: Int) throws {
        let page = Int(getpagesize())
        let length = max(page, (count + page - 1) / page * page)
        guard let pointer = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              pointer != MAP_FAILED
        else { throw SecureBytesError.allocationFailed }
        self.base = pointer
        self.mappedLength = length
        self.count = count
        self.locked = mlock(pointer, length) == 0
    }

    public convenience init(copying bytes: UnsafeRawBufferPointer) throws {
        try self.init(count: bytes.count)
        if let source = bytes.baseAddress, bytes.count > 0 {
            base.copyMemory(from: source, byteCount: bytes.count)
        }
    }

    /// Copies `data` into locked memory, then zeroes `data`'s buffer.
    public convenience init(consuming data: inout Data) throws {
        try self.init(count: data.count)
        data.withUnsafeMutableBytes { buffer in
            if let source = buffer.baseAddress, buffer.count > 0 {
                base.copyMemory(from: source, byteCount: buffer.count)
                _ = memset_s(source, buffer.count, 0, buffer.count)
            }
        }
        data = Data()
    }

    deinit {
        _ = memset_s(base, mappedLength, 0, mappedLength)
        if locked { munlock(base, mappedLength) }
        munmap(base, mappedLength)
    }

    public var wiped: Bool {
        lock.withLock { isWiped }
    }

    /// Zeroes the bytes and unlocks the memory. Later reads throw `SecureBytesError.wiped`.
    public func wipe() {
        lock.withLock {
            guard !isWiped else { return }
            _ = memset_s(base, mappedLength, 0, mappedLength)
            if locked {
                munlock(base, mappedLength)
                locked = false
            }
            isWiped = true
        }
    }

    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) throws -> R {
        lock.lock()
        defer { lock.unlock() }
        guard !isWiped else { throw SecureBytesError.wiped }
        return try body(UnsafeRawBufferPointer(start: base, count: count))
    }

    public func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) throws -> R {
        lock.lock()
        defer { lock.unlock() }
        guard !isWiped else { throw SecureBytesError.wiped }
        return try body(UnsafeMutableRawBufferPointer(start: base, count: count))
    }
}

extension Data {
    mutating func zeroAndClear() {
        withUnsafeMutableBytes { buffer in
            if let pointer = buffer.baseAddress, buffer.count > 0 {
                _ = memset_s(pointer, buffer.count, 0, buffer.count)
            }
        }
        self = Data()
    }
}
