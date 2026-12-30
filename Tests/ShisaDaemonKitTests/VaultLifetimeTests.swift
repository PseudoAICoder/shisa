#if DEBUG
import Foundation
import ShisaApple
import ShisaControl
import ShisaCore
@testable import ShisaDaemonKit
import ShisaXPC
import Testing

@Suite struct VaultLifetimeTests {
    @Test func unavailableHardwareKeepsVaultClosedWithoutRecoveryAdvice() throws {
        let failure = try #require(throws: RuntimeCheckFailure.self) {
            try VaultStartup.checkedSecrets { throw DeviceKeyError.integrityKeyUnavailable }
        }
        #expect(failure.check.blocksMount)
        #expect(failure.check.fix?.contains("restart Shisa") == true)
    }

    @Test func unavailableKeysKeepTheirAdviceAcrossEpochChanges() throws {
        let cases: [(any Error, RuntimeCheck)] = [
            (DeviceKeyError.accessControl("test"), RuntimeChecks.enclaveUnavailable),
            (DeviceKeyError.creationFailed("test"), RuntimeChecks.enclaveUnavailable),
            (DeviceKeyError.secureEnclaveUnavailable, RuntimeChecks.enclaveUnavailable),
            (SecretItemError.missingEntitlement, RuntimeChecks.keychainAccessDenied),
            (SecretItemError.unexpected(status: -1), RuntimeChecks.keychainUnavailable),
        ]
        for (error, expected) in cases {
            let epoch = EpochRefusal(RuntimeCheck(id: .epochChange, outcome: .doNotMount, detail: "test"), cause: error)
            for failure in [error, epoch] {
                let result = try #require(throws: RuntimeCheckFailure.self) {
                    try VaultStartup.checkedSecrets { throw failure }
                }
                #expect(result.check == expected)
                #expect(VaultStartup.nativeEvidence(for: result.check) == expected)
                #expect(result.check.fix?.contains("recover") == false)
            }
        }
    }

    @Test func failedKeychainOperationDoesNotImplyCorruption() throws {
        let retry = try #require(throws: RuntimeCheckFailure.self) {
            try VaultStartup.checkedSecrets { throw SecretItemError.unexpected(status: -25291) }
        }
        #expect(retry.check == RuntimeChecks.keychainUnavailable)
        #expect(retry.check.blocksMount)
        let damaged = try #require(throws: RuntimeCheckFailure.self) {
            try VaultStartup.checkedSecrets { throw SecretItemError.malformed(service: "test", account: "test") }
        }
        #expect(damaged.check != retry.check)
        #expect(damaged.check.blocksMount)
    }

    @Test(arguments: [false, true]) func replacementReleasesPreviousVault(startWatchers: Bool) throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = VaultPaths(home: home)
        try FileIO.ensureDirectory(paths.databaseFile.deletingLastPathComponent())
        let keyFile = home.appending(path: "device")
        let environment = ["SHISA_TEST_DEVICE_KEY": keyFile.path, "SHISA_TEST_APPROVE": "approve"]
        let device = try SoftwareDeviceKey()
        try device.rawRepresentation.write(to: keyFile)
        let placeholder = Data("software-test-key".utf8)
        let key = try VaultSecretsSetup.make(environment: environment).create(
            deviceKey: DeviceKeyBlobs(mlkem: placeholder, p256: placeholder))
        _ = try VaultDatabase.create(at: paths.databaseFile, integrityKey: key,
            recipients: RecipientPublicKeys(device: device.publicKeys, recovery: RecoveryKey.generate().publicKeys),
            epoch: KeychainConfiguration.securityEpoch)
        let events = try EventHub(paths: paths, reservationFailed: {}) { _ in }
        let handler = DaemonHandler(events: events, UnavailableHandler(.starting, checks: []), checks: [])
        let control = XPCControlListener(service: .anonymous(name: "lifetime"), admission: .test, handler: handler)
        let context = DaemonContext(paths: paths, environment: environment, audit: AuditLog(url: paths.auditLog),
                                    events: events, handler: handler, control: control)
        weak var database: VaultDatabase?
        weak var grants: GrantTable?
        weak var previous: ControlHandler?
        do {
            let running = try VaultSession(context, module: FSKitModule(paths: paths))
            handler.replace(running.controlHandler)
            if startWatchers {
                running.folderWatcher.start()
                running.linkEventWatcher.start()
                running.linkEventWatcher.stop()
                running.folderWatcher.stop()
            }
            previous = running.controlHandler
            database = running.store.database
            grants = running.grants
            running.beginShutdown()
            handler.vaultChanged()
        }
        #expect(previous == nil)
        #expect(grants == nil)
        #expect(database == nil)
    }
}
#endif
