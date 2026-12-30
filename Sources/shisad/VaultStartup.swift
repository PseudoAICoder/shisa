import ShisaApple
import ShisaCore

enum VaultStartup {
    static func open(_ context: DaemonContext) throws -> (VaultDatabase, ApprovalSetup) {
        let environment = context.environment
        let paths = context.paths
        let audit = context.audit
        let (secrets, database, integrityKey) = try VaultStartup.checkedSecrets {
            let secrets = VaultSecretsSetup.make(environment: environment)
            let integrityKey = try secrets.integrityKey()
            let database = try VaultDatabase.open(at: paths.databaseFile, integrityKey: integrityKey) { failure in
                audit.record(.integrityFailure, ["table": .string(failure.table), "key": .string(failure.key)])
                daemonLog("integrity failure: \(failure.table) row \(failure.key) is treated as absent")
            }
            return (secrets, database, integrityKey)
        }
        let epoch = RuntimeChecks.storeEpoch(bundle: KeychainConfiguration.securityEpoch, store: database.epoch)
        guard !epoch.blocksMount else { throw RuntimeCheckFailure(check: epoch) }
        let recipients = database.recipients
        let approval = try VaultStartup.checkedSecrets {
            try ApprovalSetup.make(environment: environment, secrets: secrets, recipients: recipients)
        }
        try VaultStartup.checkedSecrets { try secrets.upgradeIntegrityKey(matching: integrityKey) }
        return (database, approval)
    }

    static func nativeEvidence(for check: RuntimeCheck) -> RuntimeCheck? {
        let retryable = check == RuntimeChecks.integrityKeyUnavailable || check == RuntimeChecks.keychainUnavailable
        return check.id == .vaultEpoch || retryable ? check : nil
    }

    /// Runs `body`, which reads the keychain items or checks the store's MACs; a failure other than a locked
    /// keychain keeps the vault closed (install spec 7.3, 11).
    static func checkedSecrets<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch SecretItemError.lockedRetryAfterUnlock {
            throw SecretItemError.lockedRetryAfterUnlock
        } catch SecretItemError.unexpected {
            throw RuntimeCheckFailure(check: RuntimeChecks.keychainUnavailable)
        } catch let error as SecretItemError {
            throw RuntimeCheckFailure(check: RuntimeChecks.secrets(failure: describeVaultError(error)))
        } catch DeviceKeyError.integrityKeyUnavailable {
            throw RuntimeCheckFailure(check: RuntimeChecks.integrityKeyUnavailable)
        } catch let error as DeviceKeyError where error == .publicKeyMismatch || error.isUnreadableBlob {
            throw RuntimeCheckFailure(check: RuntimeChecks.secrets(failure: describeVaultError(error)))
        } catch let error as VaultDatabaseError where error.isIntegrityFailure {
            throw RuntimeCheckFailure(check: RuntimeChecks.secrets(failure: describeVaultError(error)))
        }
    }
}
