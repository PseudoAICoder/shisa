import Foundation

public final class VolumeDataAccess: @unchecked Sendable {
    public final class Item: @unchecked Sendable {
        fileprivate let volume: VolumeDataAccess
        fileprivate var generation = UUID()

        public init(volume: VolumeDataAccess) {
            self.volume = volume
        }

        public func beginRequest() -> Request? {
            volume.lock.withLock {
                guard volume.state == .active else { return nil }
                return Request(item: self, itemGeneration: generation, volumeGeneration: volume.generation)
            }
        }
    }

    public struct Request: Sendable {
        fileprivate let item: Item
        fileprivate let itemGeneration: UUID
        fileprivate let volumeGeneration: UUID

        /// Runs a synchronous operation only if the item and volume have not been invalidated.
        public func complete<T>(_ body: () throws -> T) rethrows -> T? {
            let volume = item.volume
            return try volume.lock.withLock {
                guard volume.state == .active, volume.generation == volumeGeneration, item.generation == itemGeneration else {
                    return nil
                }
                return try body()
            }
        }
    }

    private enum State {
        case inactive
        case active
        case failed
    }

    private let lock = NSLock()
    private var state = State.inactive
    private var generation = UUID()

    public init() {}

    public func activate() -> Bool {
        lock.withLock {
            guard state != .failed else { return false }
            state = .active
            return true
        }
    }

    public func deactivate() {
        lock.withLock {
            if state == .active { state = .inactive }
            generation = UUID()
        }
    }

    public func invalidate(_ items: [Item]) {
        lock.withLock {
            for item in items where item.volume === self {
                item.generation = UUID()
            }
        }
    }

    public func invalidateAll() {
        lock.withLock { generation = UUID() }
    }

    /// FSKit can reenter the module during a cache change, so the change must run outside the lock.
    public func applyCacheChange(_ change: () -> (any Error)?) -> (any Error)? {
        guard let error = change() else { return nil }
        lock.withLock { state = .failed }
        return error
    }
}
