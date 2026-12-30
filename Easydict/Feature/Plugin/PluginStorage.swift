//
//  PluginStorage.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginStorage

/// Isolated per-plugin key-value store persisted atomically at `PluginData/<plugin-id>/storage.json`.
/// Enforces a total serialized size quota (default 5 MB per plugin) and supports any JSON value.
final class PluginStorage: @unchecked Sendable {
    // MARK: Lifecycle

    convenience init(maxBytesPerPlugin: Int = 5 * 1024 * 1024) {
        self.init(pathManager: .current, fileManager: .default, maxBytesPerPlugin: maxBytesPerPlugin)
    }

    init(
        pathManager: AppPathManager = .current,
        fileManager: FileManager = .default,
        maxBytesPerPlugin: Int = 5 * 1024 * 1024
    ) {
        self.pathManager = pathManager
        self.fileManager = fileManager
        self.maxBytesPerPlugin = maxBytesPerPlugin
    }

    // MARK: Internal

    let maxBytesPerPlugin: Int

    /// Handles a wire `PluginStorageRequest` (caller is responsible for checking `permissions.storage`).
    func handle(_ request: PluginStorageRequest) throws -> PluginStorageResponse {
        switch request.operation {
        case .get:
            guard let key = request.key, !key.isEmpty else {
                throw PluginError(code: .invalidRequest, message: "Storage 'get' requires a non-empty key.")
            }
            let value = try getRawJSON(pluginID: request.pluginID, key: key)
            return PluginStorageResponse(jsonValue: value)

        case .set:
            guard let key = request.key, !key.isEmpty else {
                throw PluginError(code: .invalidRequest, message: "Storage 'set' requires a non-empty key.")
            }
            guard let jsonValue = request.jsonValue else {
                throw PluginError(code: .invalidRequest, message: "Storage 'set' requires a JSON value.")
            }
            try setRawJSON(jsonValue, pluginID: request.pluginID, key: key)
            return PluginStorageResponse()

        case .remove:
            guard let key = request.key, !key.isEmpty else {
                throw PluginError(code: .invalidRequest, message: "Storage 'remove' requires a non-empty key.")
            }
            try remove(pluginID: request.pluginID, key: key)
            return PluginStorageResponse()

        case .keys:
            let allKeys = try keys(pluginID: request.pluginID)
            return PluginStorageResponse(keys: allKeys)

        case .clear:
            try clear(pluginID: request.pluginID)
            return PluginStorageResponse()
        }
    }

    /// Reads the raw JSON representation of a stored value for `key`, or `nil` if absent.
    func getRawJSON(pluginID: String, key: String) throws -> String? {
        try lock.withLock {
            let store = try loadDictionaryLocked(pluginID: pluginID)
            guard let value = store[key] else { return nil }
            return try serializeFragment(value)
        }
    }

    /// Stores a JSON-encoded value under `key`, rejecting writes that would exceed `maxBytesPerPlugin`.
    func setRawJSON(_ jsonValue: String, pluginID: String, key: String) throws {
        let parsedValue = try parseFragment(jsonValue)
        try lock.withLock {
            var store = try loadDictionaryLocked(pluginID: pluginID)
            store[key] = parsedValue
            try saveDictionaryLocked(store, pluginID: pluginID)
        }
    }

    func remove(pluginID: String, key: String) throws {
        try lock.withLock {
            var store = try loadDictionaryLocked(pluginID: pluginID)
            guard store.removeValue(forKey: key) != nil else { return }
            try saveDictionaryLocked(store, pluginID: pluginID)
        }
    }

    func keys(pluginID: String) throws -> [String] {
        try lock.withLock {
            let store = try loadDictionaryLocked(pluginID: pluginID)
            return store.keys.sorted()
        }
    }

    func clear(pluginID: String) throws {
        try lock.withLock {
            let fileURL = pathManager.pluginStorageFileURL(for: pluginID)
            guard fileManager.fileExists(atPath: fileURL.path) else { return }
            try saveDictionaryLocked([:], pluginID: pluginID)
        }
    }

    // MARK: Private

    private let pathManager: AppPathManager
    private let fileManager: FileManager
    private let lock = NSLock()

    private func loadDictionaryLocked(pluginID: String) throws -> [String: Any] {
        let fileURL = pathManager.pluginStorageFileURL(for: pluginID)
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { return [:] }
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dictionary = object as? [String: Any] else {
            return [:]
        }
        return dictionary
    }

    private func saveDictionaryLocked(_ dictionary: [String: Any], pluginID: String) throws {
        let data = try JSONSerialization.data(
            withJSONObject: dictionary,
            options: [.sortedKeys]
        )
        guard data.count <= maxBytesPerPlugin else {
            throw PluginError(
                code: .storageQuotaExceeded,
                message: "Plugin storage exceeds quota of \(maxBytesPerPlugin) bytes."
            )
        }

        let dirURL = pathManager.pluginDataDirectory(for: pluginID)
        try pathManager.ensureDirectoryExists(at: dirURL)
        let fileURL = pathManager.pluginStorageFileURL(for: pluginID)
        try data.write(to: fileURL, options: .atomic)
    }

    private func parseFragment(_ jsonString: String) throws -> Any {
        guard let data = jsonString.data(using: .utf8) else {
            throw PluginError(code: .invalidRequest, message: "Storage value must be valid UTF-8 JSON.")
        }
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw PluginError(code: .invalidRequest, message: "Invalid JSON value for storage: \(error)")
        }
    }

    private func serializeFragment(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        guard let str = String(data: data, encoding: .utf8) else {
            throw PluginError(code: .invalidResult, message: "Failed to encode stored JSON value.")
        }
        return str
    }
}
