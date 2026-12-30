import CryptoKit
import Foundation
import Security
import ShisaCore

/// Where the vault's items live (install spec 5.2, 7.1, 7.4): the keychain access group of the security epoch, and
/// the service names. Release and Debug builds use different groups and services, so they never share items.
public struct KeychainConfiguration: Equatable, Sendable {
    public static var teamID: String { BuildIdentity.teamID }
    public static var securityEpoch: Int { SecurityEpochs.running.current }

    public let accessGroup: String
    public let names: SecretItemNames

    public init(accessGroup: String, names: SecretItemNames) {
        self.accessGroup = accessGroup
        self.names = names
    }

    public static func release(epoch: Int = securityEpoch) -> KeychainConfiguration {
        make(identity: BuildIdentity(flavor: .release), epoch: epoch)
    }

    public static func debug(epoch: Int = securityEpoch) -> KeychainConfiguration {
        make(identity: BuildIdentity(flavor: .debug), epoch: epoch)
    }

    public static var current: KeychainConfiguration { current(epoch: securityEpoch) }

    public static func current(epoch: Int) -> KeychainConfiguration {
        make(identity: .current, epoch: epoch)
    }

    private static func make(identity: BuildIdentity, epoch: Int) -> KeychainConfiguration {
        KeychainConfiguration(
            accessGroup: "\(identity.team).\(identity.base).e\(epoch)",
            names: SecretItemNames(servicePrefix: identity.base)
        )
    }
}

/// Generic password items in the data protection keychain, in one access group, readable only while this Mac is
/// unlocked and never copied to another device.
public struct KeychainItemStore: SecretItemStore {
    public let accessGroup: String

    public init(accessGroup: String) {
        self.accessGroup = accessGroup
    }

    public init(configuration: KeychainConfiguration) {
        self.init(accessGroup: configuration.accessGroup)
    }

    func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func readQuery(service: String, account: String) -> [String: Any] {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    func addQuery(service: String, account: String, data: Data) -> [String: Any] {
        var query = baseQuery(service: service, account: account)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecAttrSynchronizable as String] = false
        query[kSecValueData as String] = data
        return query
    }

    public func contains(service: String, account: String) throws -> Bool {
        let status = SecItemCopyMatching(baseQuery(service: service, account: account) as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        try Self.check(status, service: service, account: account)
        return true
    }

    public func addIntegrityKey(_ key: SymmetricKey, service: String) throws {
        let envelope = IntegrityKeyEnvelope.secureEnclave(group: accessGroup, service: service)
        do {
            try add(service: service, account: SecretItemNames.integrityAccount, data: envelope.wrap(key))
        } catch {
            if DeviceKey.isLocked(error) { throw SecretItemError.lockedRetryAfterUnlock }
            throw error
        }
    }

    public func readIntegrityKey(service: String) throws -> SymmetricKey? {
        let account = SecretItemNames.integrityAccount
        guard var item = try read(service: service, account: account) else { return nil }
        let envelope = IntegrityKeyEnvelope.secureEnclave(group: accessGroup, service: service)
        return try envelope.load(&item)
    }

    public func upgradeIntegrityKey(matching key: SymmetricKey, service: String) throws {
        let account = SecretItemNames.integrityAccount
        guard var item = try read(service: service, account: account) else {
            throw SecretItemError.notFound(service: service, account: account)
        }
        let envelope = IntegrityKeyEnvelope.secureEnclave(group: accessGroup, service: service)
        try Self.upgrade(&item, matching: key, envelope: envelope, update: { wrapped in
            let query = baseQuery(service: service, account: account)
            return SecItemUpdate(query as CFDictionary, [kSecValueData as String: wrapped] as CFDictionary)
        }, readBack: { try read(service: service, account: account) })
    }

    static func upgrade(_ item: inout Data, matching key: SymmetricKey, envelope: IntegrityKeyEnvelope,
                        update: (Data) -> OSStatus, readBack: () throws -> Data?) throws {
        let account = SecretItemNames.integrityAccount
        try envelope.upgrade(&item, matching: key) { wrapped in
            try check(update(wrapped), service: envelope.service, account: account)
            guard var saved = try readBack(), try envelope.load(&saved) == key, saved == wrapped else {
                throw SecretItemError.malformed(service: envelope.service, account: account)
            }
        }
    }

    public func read(service: String, account: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(readQuery(service: service, account: account) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status, service: service, account: account)
        guard let data = result as? Data else { throw SecretItemError.malformed(service: service, account: account) }
        return data
    }

    public func add(service: String, account: String, data: Data) throws {
        let status = SecItemAdd(addQuery(service: service, account: account, data: data) as CFDictionary, nil)
        try Self.check(status, service: service, account: account)
    }

    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        if status == errSecItemNotFound { return }
        try Self.check(status, service: service, account: account)
    }

    static func check(_ status: OSStatus, service: String, account: String) throws {
        if let error = error(for: status, service: service, account: account) { throw error }
    }

    static func error(for status: OSStatus, service: String, account: String) -> SecretItemError? {
        switch status {
        case errSecSuccess: nil
        case errSecInteractionNotAllowed: .lockedRetryAfterUnlock
        case errSecMissingEntitlement: .missingEntitlement
        case errSecDuplicateItem: .duplicate(service: service, account: account)
        case errSecItemNotFound: .notFound(service: service, account: account)
        default: .unexpected(status: status)
        }
    }
}
