#if DEBUG
import Foundation
import Security
import ShisaApple
import ShisaCore

enum TestKeychainItems {
    static let argument = "--test-keychain-items"
    static let usage = "usage: shisad \(argument) count|delete"

    static func run(_ arguments: [String]) -> Int32? {
        guard arguments.count > 1, arguments[1] == argument else { return nil }
        guard arguments.count == 3 else { return fail(usage) }
        switch arguments[2] {
        case "count": return count()
        case "delete": return delete()
        default: return fail(usage)
        }
    }

    static var configurations: [KeychainConfiguration] {
        let epochs = SecurityEpochs.running
        return ([epochs.current] + (epochs.previous.map { [$0] } ?? [])).map { KeychainConfiguration.current(epoch: $0) }
    }

    static func count() -> Int32 {
        for configuration in configurations {
            let items: [(service: String, account: String)]
            do {
                items = try listItems(group: configuration.accessGroup)
            } catch {
                return fail("cannot list \(configuration.accessGroup): \(error)")
            }
            print("group \(configuration.accessGroup) items \(items.count)")
            for item in items { print("item \(configuration.accessGroup) \(item.service) \(item.account)") }
        }
        return 0
    }

    static func delete() -> Int32 {
        for configuration in configurations {
            let secrets = VaultSecrets(store: KeychainItemStore(configuration: configuration), names: configuration.names)
            do {
                try secrets.removeAll()
            } catch {
                return fail("cannot delete the vault's items in \(configuration.accessGroup): \(error)")
            }
            print("deleted the vault's items in \(configuration.accessGroup)")
        }
        return 0
    }

    static func listItems(group: String) throws -> [(service: String, account: String)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: group,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretItemError.unexpected(status: status) }
        let attributes = result as? [[String: Any]] ?? []
        return attributes.map { item in
            (item[kSecAttrService as String] as? String ?? "?", item[kSecAttrAccount as String] as? String ?? "?")
        }.sorted { ($0.service, $0.account) < ($1.service, $1.account) }
    }

    static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("shisad: \(message)\n".utf8))
        return 1
    }
}
#endif
