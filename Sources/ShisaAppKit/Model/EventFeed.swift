import Foundation
import ShisaClient
import ShisaCore
import Synchronization

public final class EventFeed: Sendable {
    public static let pauses: [TimeInterval] = [0.5, 1, 2, 5, 10, 30]

    private struct State {
        var stream: (any EventStream)?
        var stopped = false
    }

    private let client: VaultClient
    private let installation: @Sendable () throws -> UUID?
    private let pause: @Sendable (TimeInterval) async -> Void
    private let state = Mutex(State())

    public convenience init(client: VaultClient) {
        self.init(client: client, installation: { try EventIDStore.installation(paths: client.paths) })
    }

    init(client: VaultClient, installation: @escaping @Sendable () throws -> UUID?,
         pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.client = client
        self.installation = installation
        self.pause = pause
    }

    @MainActor
    func run(refresh: () async -> Bool, resume: (UUID) -> Int, connected: (UUID) -> Void,
             handle: (UUID, Event) async -> Void) async {
        var failures = 0
        while !stopped {
            guard await refresh(), !stopped else { return }
            do {
                guard let identity = try await OffMain.run(installation) else { throw ClientError.daemonNotRunning }
                let after = resume(identity)
                let stream = try await OffMain.run { [client, installation] in
                    let stream = try client.events(after: after)
                    do {
                        guard try installation() == identity else { throw ClientError.daemonNotRunning }
                        return stream
                    } catch {
                        stream.close()
                        throw error
                    }
                }
                let accepted = state.withLock { state in
                    guard !state.stopped else { return false }
                    state.stream = stream
                    return true
                }
                defer {
                    state.withLock { $0.stream = nil }
                    stream.close()
                }
                guard accepted else { return }
                failures = 0
                connected(identity)
                guard await refresh() else { return }
                while !stopped, let event = try await OffMain.run({ try stream.next() }) {
                    guard !stopped else { return }
                    await handle(identity, event)
                }
            } catch ClientError.unsupportedVersion {
                return
            } catch {}
            guard !stopped else { return }
            await pause(Self.pauses[min(failures, Self.pauses.count - 1)])
            failures += 1
        }
    }

    public func answer(_ id: Int, visible: Bool) async {
        guard let stream = state.withLock(\.stream) else { return }
        do {
            try await OffMain.run { try stream.shown(id, visible: visible) }
        } catch {
            stream.close()
        }
    }

    public func stop() {
        let stream = state.withLock { state in
            state.stopped = true
            return state.stream
        }
        stream?.close()
    }

    private var stopped: Bool { Task.isCancelled || state.withLock(\.stopped) }
}
