import Foundation

public final class VolumeDataAccess: @unchecked Sendable {
    public final class Item: @unchecked Sendable {
        fileprivate let volume: VolumeDataAccess
        fileprivate var generation = UUID()
        fileprivate var grant: UUID?
        fileprivate var opening: UUID?
        fileprivate var revoked: Set<UUID> = []

        public init(volume: VolumeDataAccess) {
            self.volume = volume
        }

        public func beginOpen() -> Open? {
            volume.lock.withLock {
                guard volume.state == .active else { return nil }
                let ticket = UUID()
                opening = ticket
                revoked.removeAll()
                return Open(item: self, ticket: ticket, volumeGeneration: volume.generation)
            }
        }

        public func revoke(_ generations: Set<UUID>) -> Bool {
            volume.lock.withLock {
                if opening != nil { revoked.formUnion(generations) }
                guard let grant, generations.contains(grant) else { return false }
                self.grant = nil
                generation = UUID()
                return true
            }
        }

        public func beginRequest() -> Request? {
            volume.lock.withLock {
                guard volume.state == .active else { return nil }
                return Request(item: self, itemGeneration: generation, volumeGeneration: volume.generation, grant: grant)
            }
        }
    }

    public struct Open: Sendable {
        fileprivate let item: Item
        fileprivate let ticket: UUID
        fileprivate let volumeGeneration: UUID

        @discardableResult
        public func finish(grant: UUID?) -> Bool {
            let volume = item.volume
            return volume.lock.withLock {
                guard item.opening == ticket else { return false }
                defer {
                    item.opening = nil
                    item.revoked.removeAll()
                }
                guard volume.state == .active, volume.generation == volumeGeneration,
                      let grant, !item.revoked.contains(grant) else { return false }
                item.grant = grant
                return true
            }
        }
    }

    public struct Request: Sendable {
        fileprivate let item: Item
        fileprivate let itemGeneration: UUID
        fileprivate let volumeGeneration: UUID

        public let grant: UUID?

        /// Runs a synchronous operation only if the item and volume have not been invalidated.
        public func complete<T>(_ body: () throws -> T) rethrows -> T? {
            let volume = item.volume
            return try volume.lock.withLock {
                guard volume.state == .active, volume.generation == volumeGeneration, item.generation == itemGeneration,
                      item.grant == grant else {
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
                item.opening = nil
                item.grant = nil
                item.revoked.removeAll()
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
