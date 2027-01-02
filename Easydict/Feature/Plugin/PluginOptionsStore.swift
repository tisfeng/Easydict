//
//  PluginOptionsStore.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginOptionsStoreError

enum PluginOptionsStoreError: Error, LocalizedError, Equatable, Sendable {
    case secretOptionForbidden(key: String)
    case unknownOption(key: String)
    case invalidOptionValue(key: String, reason: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .secretOptionForbidden(key):
            "Option '\(key)' is a secret and must be stored in Keychain, never in options.json."
        case let .unknownOption(key):
            "Option '\(key)' is not declared in the plugin manifest."
        case let .invalidOptionValue(key, reason):
            "Invalid value for option '\(key)': \(reason)"
        }
    }
}

// MARK: - PluginOptionsStore

/// Persists non-secret plugin options in `PluginData/<plugin-id>/options.json`.
/// Secret options are strictly rejected here and must be stored via `PluginSecretStoring`.
final class PluginOptionsStore: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        pathManager: AppPathManager = .current,
        fileManager: FileManager = .default
    ) {
        self.pathManager = pathManager
        self.fileManager = fileManager
    }

    // MARK: Internal

    func loadStoredOptions(pluginID: String) -> [String: PluginOptionValue] {
        let fileURL = pathManager.pluginOptionsFileURL(for: pluginID)
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: PluginOptionValue].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    /// Returns effective non-secret option values with manifest defaults applied.
    func resolvedOptions(for manifest: PluginManifest) -> [String: PluginOptionValue] {
        let stored = loadStoredOptions(pluginID: manifest.id)
        var resolved: [String: PluginOptionValue] = [:]

        for field in manifest.nonSecretOptionFields {
            if let value = stored[field.key], isValidValue(value, for: field) {
                resolved[field.key] = value
            } else if let defaultValue = field.defaultValue {
                resolved[field.key] = defaultValue
            } else if field.type == .select, let firstChoice = field.options?.first?.value {
                resolved[field.key] = .string(firstChoice)
            }
        }
        return resolved
    }

    /// Loads historical Keychain secret key names persisted alongside `PluginData/<pluginID>/`.
    func loadKnownSecretKeys(pluginID: String) -> [String] {
        let fileURL = secretKeysFileURL(for: pluginID)
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let keys = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return keys
    }

    /// Persists the union of known secret key names inside `PluginData/<pluginID>/` so uninstalling
    /// with retained data preserves the key index for a later full purge.
    func recordKnownSecretKeys(_ keys: [String], pluginID: String) {
        let filtered = keys.filter { !$0.isEmpty }
        guard !filtered.isEmpty else { return }
        lock.withLock {
            let merged = Array(Set(loadKnownSecretKeys(pluginID: pluginID)).union(filtered)).sorted()
            let dirURL = pathManager.pluginDataDirectory(for: pluginID)
            try? pathManager.ensureDirectoryExists(at: dirURL)
            if let data = try? JSONEncoder().encode(merged) {
                try? data.write(to: secretKeysFileURL(for: pluginID), options: .atomic)
            }
        }
    }

    func setOption(
        _ value: PluginOptionValue?,
        key: String,
        for manifest: PluginManifest
    ) throws {
        guard let field = (manifest.options ?? []).first(where: { $0.key == key }) else {
            throw PluginOptionsStoreError.unknownOption(key: key)
        }
        guard field.type != .secret else {
            throw PluginOptionsStoreError.secretOptionForbidden(key: key)
        }
        if let value {
            try validateValue(value, for: field)
        }

        try lock.withLock {
            var current = loadStoredOptions(pluginID: manifest.id)
            if let value {
                current[key] = value
            } else {
                current.removeValue(forKey: key)
            }
            try saveOptionsLocked(current, pluginID: manifest.id)
        }
    }

    func saveOptions(
        _ values: [String: PluginOptionValue],
        for manifest: PluginManifest
    ) throws {
        let fieldsByKey = Dictionary(uniqueKeysWithValues: (manifest.options ?? []).map { ($0.key, $0) })
        var sanitized: [String: PluginOptionValue] = [:]

        for (key, value) in values {
            guard let field = fieldsByKey[key] else {
                throw PluginOptionsStoreError.unknownOption(key: key)
            }
            guard field.type != .secret else {
                throw PluginOptionsStoreError.secretOptionForbidden(key: key)
            }
            try validateValue(value, for: field)
            sanitized[key] = value
        }

        try lock.withLock {
            try saveOptionsLocked(sanitized, pluginID: manifest.id)
        }
    }

    func removePluginData(pluginID: String) throws {
        try lock.withLock {
            let dirURL = pathManager.pluginDataDirectory(for: pluginID)
            if fileManager.fileExists(atPath: dirURL.path) {
                try fileManager.removeItem(at: dirURL)
            }
        }
    }

    // MARK: Private

    private let pathManager: AppPathManager
    private let fileManager: FileManager
    private let lock = NSLock()

    private func secretKeysFileURL(for pluginID: String) -> URL {
        pathManager.pluginDataDirectory(for: pluginID).appendingPathComponent("secret-keys.json")
    }

    private func saveOptionsLocked(_ values: [String: PluginOptionValue], pluginID: String) throws {
        let dirURL = pathManager.pluginDataDirectory(for: pluginID)
        try pathManager.ensureDirectoryExists(at: dirURL)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(values)
        let fileURL = pathManager.pluginOptionsFileURL(for: pluginID)
        try data.write(to: fileURL, options: .atomic)
    }

    private func isValidValue(_ value: PluginOptionValue, for field: PluginOptionField) -> Bool {
        (try? validateValue(value, for: field)) != nil
    }

    private func validateValue(_ value: PluginOptionValue, for field: PluginOptionField) throws {
        switch field.type {
        case .secret:
            throw PluginOptionsStoreError.secretOptionForbidden(key: field.key)
        case .text, .textarea:
            guard value.stringValue != nil else {
                throw PluginOptionsStoreError.invalidOptionValue(key: field.key, reason: "Expected string.")
            }
        case .boolean:
            guard value.boolValue != nil else {
                throw PluginOptionsStoreError.invalidOptionValue(key: field.key, reason: "Expected boolean.")
            }
        case .number:
            guard let num = value.numberValue else {
                throw PluginOptionsStoreError.invalidOptionValue(key: field.key, reason: "Expected number.")
            }
            if let min = field.min, num < min {
                throw PluginOptionsStoreError.invalidOptionValue(key: field.key, reason: "Value must be >= \(min).")
            }
            if let max = field.max, num > max {
                throw PluginOptionsStoreError.invalidOptionValue(key: field.key, reason: "Value must be <= \(max).")
            }
        case .select:
            guard let str = value.stringValue else {
                throw PluginOptionsStoreError.invalidOptionValue(key: field.key, reason: "Expected string choice.")
            }
            let allowed = Set((field.options ?? []).map(\.value))
            guard allowed.contains(str) else {
                throw PluginOptionsStoreError.invalidOptionValue(
                    key: field.key,
                    reason: "'\(str)' is not a declared choice."
                )
            }
        }
    }
}
