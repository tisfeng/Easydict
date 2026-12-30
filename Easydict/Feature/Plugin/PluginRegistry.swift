//
//  PluginRegistry.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginSourceKind

enum PluginSourceKind: Codable, Equatable, Sendable {
    case archive
    case developmentFolder(path: String)
}

// MARK: - PluginRecord

/// Persisted metadata and authorization state for an installed plugin in `PluginRegistry/installed.json`.
struct PluginRecord: Codable, Equatable, Sendable, Identifiable {
    // MARK: Lifecycle

    init(
        manifest: PluginManifest,
        sourceKind: PluginSourceKind,
        installedAt: Date = Date(),
        updatedAt: Date = Date(),
        enabled: Bool = false,
        approvedNetworkScopes: [PluginNetworkScope] = [.publicHTTPS],
        approvedDirectSecretRead: Bool = false,
        approvedBuiltInServices: Bool = false,
        knownSecretKeys: [String] = []
    ) {
        self.id = manifest.id
        self.manifest = manifest
        self.sourceKind = sourceKind
        self.installedAt = installedAt
        self.updatedAt = updatedAt
        self.enabled = enabled
        self.approvedNetworkScopes = Array(Set(approvedNetworkScopes).union([.publicHTTPS]))
            .sorted { $0.rawValue < $1.rawValue }
        self.approvedDirectSecretRead = approvedDirectSecretRead
        self.approvedBuiltInServices = approvedBuiltInServices
        self.knownSecretKeys = Array(
            Set(knownSecretKeys).union(manifest.secretOptionFields.map(\.key))
        ).sorted()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.manifest = try container.decode(PluginManifest.self, forKey: .manifest)
        self.sourceKind = try container.decode(PluginSourceKind.self, forKey: .sourceKind)
        self.installedAt = try container.decode(Date.self, forKey: .installedAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.enabled = try container.decode(Bool.self, forKey: .enabled)
        let scopes = try container.decodeIfPresent([PluginNetworkScope].self, forKey: .approvedNetworkScopes)
            ?? [.publicHTTPS]
        self.approvedNetworkScopes = Array(Set(scopes).union([.publicHTTPS]))
            .sorted { $0.rawValue < $1.rawValue }
        self.approvedDirectSecretRead = try container.decodeIfPresent(Bool.self, forKey: .approvedDirectSecretRead)
            ?? false
        self.approvedBuiltInServices = try container.decodeIfPresent(Bool.self, forKey: .approvedBuiltInServices)
            ?? false
        let persistedKeys = try container.decodeIfPresent([String].self, forKey: .knownSecretKeys) ?? []
        self.knownSecretKeys = Array(
            Set(persistedKeys).union(manifest.secretOptionFields.map(\.key))
        ).sorted()
    }

    // MARK: Internal

    let id: String
    var manifest: PluginManifest
    var sourceKind: PluginSourceKind
    var installedAt: Date
    var updatedAt: Date
    var enabled: Bool
    var approvedNetworkScopes: [PluginNetworkScope]
    var approvedDirectSecretRead: Bool
    var approvedBuiltInServices: Bool
    var knownSecretKeys: [String]

    var serviceType: ServiceType {
        manifest.serviceType
    }

    var isDevelopmentFolder: Bool {
        if case .developmentFolder = sourceKind { return true }
        return false
    }

    var approvedNetworkScopeSet: Set<PluginNetworkScope> {
        Set(approvedNetworkScopes).union([.publicHTTPS])
    }
}

// MARK: - PluginRegistrySnapshot

struct PluginRegistrySnapshot: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var disableAllPlugins = false
    var plugins: [PluginRecord] = []
}

// MARK: - PluginRegistry

/// Atomic JSON persistence for `PluginRegistry/installed.json`.
final class PluginRegistry: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        pathManager: AppPathManager = .current,
        fileManager: FileManager = .default
    ) {
        self.pathManager = pathManager
        self.fileManager = fileManager
    }

    // MARK: Internal

    func load() -> PluginRegistrySnapshot {
        lock.withLock {
            let fileURL = pathManager.pluginRegistryFileURL
            guard fileManager.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL)
            else {
                return PluginRegistrySnapshot()
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(PluginRegistrySnapshot.self, from: data)) ?? PluginRegistrySnapshot()
        }
    }

    func save(_ snapshot: PluginRegistrySnapshot) throws {
        try lock.withLock {
            try pathManager.ensureDirectoryExists(at: pathManager.pluginRegistryDirectory)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: pathManager.pluginRegistryFileURL, options: .atomic)
        }
    }

    // MARK: Private

    private let pathManager: AppPathManager
    private let fileManager: FileManager
    private let lock = NSLock()
}
