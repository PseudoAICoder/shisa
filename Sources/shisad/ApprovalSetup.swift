import Foundation
import ShisaApple
import ShisaCore

struct ApprovalSetup: Sendable {
    let unlocker: any Unlocker
    let modeName: String
    let watchedParent: pid_t?

    static func make(environment: [String: String], secrets: VaultSecrets, recipients: RecipientPublicKeys) throws -> ApprovalSetup {
        #if DEBUG
        if let testMode = try TestMode.load(environment) {
            let deviceKey = testMode.deviceKey(secrets: secrets)
            guard recipients.device == deviceKey.publicKeys else {
                throw StartupError(description: "the test device key does not match the device public keys in the vault")
            }
            return ApprovalSetup(
                unlocker: ApproverUnlocker(approver: testMode.approver, deviceKey: deviceKey),
                modeName: "test",
                watchedParent: testMode.watchedParent
            )
        }
        #endif
        let device = try DeviceKey(blobs: secrets.deviceKeyBlobs(), expectedPublicKeys: recipients.device)
        return ApprovalSetup(
            unlocker: SecureEnclaveUnlocker(device: device),
            modeName: "secure_enclave",
            watchedParent: nil
        )
    }
}

enum VaultSecretsSetup {
    static func make(environment: [String: String], epoch: Int = KeychainConfiguration.securityEpoch) -> VaultSecrets {
        let configuration = KeychainConfiguration.current(epoch: epoch)
        #if DEBUG
        if let directory = TestMode.secretItemsDirectory(environment, epoch: epoch) {
            return VaultSecrets(store: FileSecretStore(directory: directory), names: configuration.names)
        }
        #endif
        return VaultSecrets(store: KeychainItemStore(configuration: configuration), names: configuration.names)
    }

    static func epochKeys(environment: [String: String]) throws -> any EpochKeyProvider {
        #if DEBUG
        if let testMode = try TestMode.load(environment) { return testMode.epochKeys }
        #endif
        return SecureEnclaveEpochKeys()
    }
}
