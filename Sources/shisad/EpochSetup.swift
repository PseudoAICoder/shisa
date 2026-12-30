import Dispatch
import Foundation
import ShisaApple
import ShisaControl
import ShisaCore
import Synchronization

/// Runs the epoch check and a pending epoch change (install spec 7.4) before the daemon opens the vault.
enum EpochSetup {
    static func prepare(_ context: DaemonContext) throws {
        let epochs = SecurityEpochs.running
        let environment = context.environment
        let events = context.events
        let startup = EpochStartup(
            epochs: epochs, database: context.paths.databaseFile,
            secrets: { VaultSecretsSetup.make(environment: environment, epoch: $0) },
            keys: try VaultSecretsSetup.epochKeys(environment: environment),
            audit: context.audit, notify: { events.report(.epochChange($0, from: epochs.previous, to: epochs.current)) }
        )
        if epochs.previous != nil {
            context.handler.replace(UnavailableHandler(.starting, checks: context.handler.checks))
        }
        do {
            try VaultStartup.checkedSecrets {
                let result: Result<Void, any Error> = MainRunLoop.run {
                    Result { try waitFor { try await startup.prepare() } }
                }
                try result.get()
            }
        } catch let refusal as EpochRefusal {
            throw RuntimeCheckFailure(check: refusal.check)
        }
    }

    static func waitFor(_ body: @escaping @Sendable () async throws -> Void) throws {
        let result = Mutex<Result<Void, any Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                try await body()
                result.withLock { $0 = .success(()) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        try result.withLock { $0 ?? .success(()) }.get()
    }
}
