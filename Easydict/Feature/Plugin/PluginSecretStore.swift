//
//  PluginSecretStore.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import Security

// MARK: - PluginSecretStoreError

enum PluginSecretStoreError: Error, LocalizedError, Equatable, Sendable {
    case keychainError(status: OSStatus, operation: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .keychainError(status, operation):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain \(operation) failed: \(message)"
        }
    }
}

// MARK: - PluginSecretStoring

/// Isolated secret storage scoped strictly by `(pluginID, key)`.
/// Never reads or exposes built-in Easydict service credentials.
protocol PluginSecretStoring: Sendable {
    func setSecret(_ value: String, pluginID: String, key: String) throws
    func secret(pluginID: String, key: String) throws -> String?
    func hasSecret(pluginID: String, key: String) -> Bool
    func removeSecret(pluginID: String, key: String) throws
    func removeAllSecrets(pluginID: String, keys: [String]) throws
}

// MARK: - KeychainPluginSecretStore

/// macOS Keychain implementation scoped to `<bundle-id>.plugin-secrets` and `<plugin-id>::<option-key>`.
final class KeychainPluginSecretStore: PluginSecretStoring, @unchecked Sendable {
    // MARK: Lifecycle

    init(serviceName: String? = nil) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.izual.Easydict"
        self.serviceName = serviceName ?? "\(bundleID).plugin-secrets"
    }

    // MARK: Internal

    let serviceName: String

    func setSecret(_ value: String, pluginID: String, key: String) throws {
        let account = accountKey(pluginID: pluginID, key: key)
        let data = Data(value.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw PluginSecretStoreError.keychainError(status: updateStatus, operation: "update")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw PluginSecretStoreError.keychainError(status: addStatus, operation: "add")
        }
    }

    func secret(pluginID: String, key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountKey(pluginID: pluginID, key: key),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw PluginSecretStoreError.keychainError(status: status, operation: "read")
        }
        guard let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func hasSecret(pluginID: String, key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountKey(pluginID: pluginID, key: key),
            kSecReturnAttributes as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    func removeSecret(pluginID: String, key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountKey(pluginID: pluginID, key: key),
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PluginSecretStoreError.keychainError(status: status, operation: "delete")
        }
    }

    func removeAllSecrets(pluginID: String, keys: [String]) throws {
        for key in keys {
            try removeSecret(pluginID: pluginID, key: key)
        }
    }

    // MARK: Private

    private func accountKey(pluginID: String, key: String) -> String {
        "\(pluginID)::\(key)"
    }
}

// MARK: - InMemoryPluginSecretStore

/// Thread-safe in-memory secret store used for isolated unit tests without macOS Keychain prompts.
final class InMemoryPluginSecretStore: PluginSecretStoring, @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    func setSecret(_ value: String, pluginID: String, key: String) throws {
        lock.withLock {
            storage[EntryKey(pluginID: pluginID, key: key)] = value
        }
    }

    func secret(pluginID: String, key: String) throws -> String? {
        lock.withLock {
            storage[EntryKey(pluginID: pluginID, key: key)]
        }
    }

    func hasSecret(pluginID: String, key: String) -> Bool {
        lock.withLock {
            storage[EntryKey(pluginID: pluginID, key: key)] != nil
        }
    }

    func removeSecret(pluginID: String, key: String) throws {
        lock.withLock {
            _ = storage.removeValue(forKey: EntryKey(pluginID: pluginID, key: key))
        }
    }

    func removeAllSecrets(pluginID: String, keys: [String]) throws {
        lock.withLock {
            if keys.isEmpty {
                storage = storage.filter { $0.key.pluginID != pluginID }
            } else {
                for key in keys {
                    storage.removeValue(forKey: EntryKey(pluginID: pluginID, key: key))
                }
            }
        }
    }

    // MARK: Private

    private struct EntryKey: Hashable {
        let pluginID: String
        let key: String
    }

    private let lock = NSLock()
    private var storage: [EntryKey: String] = [:]
}
