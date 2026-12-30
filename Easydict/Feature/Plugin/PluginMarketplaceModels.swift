//
//  PluginMarketplaceModels.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/29.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginMarketplaceCategory

/// High-level category for filtering plugins in the in-app marketplace.
enum PluginMarketplaceCategory: String, Codable, Equatable, Sendable, CaseIterable {
    case translation, dictionary, action, other

    // MARK: Lifecycle

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        self = PluginMarketplaceCategory(rawValue: rawValue.lowercased()) ?? .other
    }
}

// MARK: - PluginMarketplacePermissionsSummary

/// Summary of permissions declared by a marketplace plugin entry for preview before download.
struct PluginMarketplacePermissionsSummary: Codable, Equatable, Sendable {
    var network: [String] = []
    var requiresApiKey = false
}

extension PluginMarketplacePermissionsSummary {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.network = try container.decodeIfPresent([String].self, forKey: .network) ?? []
        self.requiresApiKey = try container.decodeIfPresent(Bool.self, forKey: .requiresApiKey) ?? false
    }
}

// MARK: - PluginMarketplaceEntry

/// Single plugin listing entry published in `registry.json`.
struct PluginMarketplaceEntry: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var description: String
    var author: String
    var version: String
    var apiVersion: Int
    var category: PluginMarketplaceCategory
    var tags: [String] = []
    var capabilities: [String] = []
    var iconURL: String?
    var downloadURL: String
    var sha256: String
    var homepage: String?
    var permissionsSummary = PluginMarketplacePermissionsSummary()
    var verified = false
}

extension PluginMarketplaceEntry {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.description = try container.decode(String.self, forKey: .description)
        self.author = try container.decode(String.self, forKey: .author)
        self.version = try container.decode(String.self, forKey: .version)
        self.apiVersion = try container.decode(Int.self, forKey: .apiVersion)
        self.category = try container.decodeIfPresent(PluginMarketplaceCategory.self, forKey: .category) ?? .other
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.capabilities = try container.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        self.iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
        self.downloadURL = try container.decode(String.self, forKey: .downloadURL)
        self.sha256 = try container.decode(String.self, forKey: .sha256)
        self.homepage = try container.decodeIfPresent(String.self, forKey: .homepage)
        self.permissionsSummary = try container.decodeIfPresent(
            PluginMarketplacePermissionsSummary.self,
            forKey: .permissionsSummary
        ) ?? PluginMarketplacePermissionsSummary()
        self.verified = try container.decodeIfPresent(Bool.self, forKey: .verified) ?? false
    }
}

// MARK: - PluginMarketplaceRegistry

/// Top-level marketplace index schema (`registry.json`).
struct PluginMarketplaceRegistry: Codable, Equatable, Sendable {
    static let supportedSchemaVersion = 1

    var schemaVersion = 1
    var updatedAt: String
    var plugins: [PluginMarketplaceEntry]
}

// MARK: - PluginMarketplaceFetchResult

/// Result of fetching the marketplace registry, indicating whether it came from network or offline disk cache.
struct PluginMarketplaceFetchResult: Equatable, Sendable {
    var registry: PluginMarketplaceRegistry
    var sourceURL: URL?
    var isFromCache: Bool
}

// MARK: - PluginMarketplaceError

enum PluginMarketplaceError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case insecureDownloadURL(String)
    case httpError(statusCode: Int, url: String)
    case networkError(String)
    case invalidRegistryData(String)
    case unsupportedSchemaVersion(Int)
    case packageTooLarge(bytes: Int, limit: Int)
    case emptyPackage
    case invalidChecksum(String)
    case checksumMismatch(expected: String, actual: String)
    case allSourcesFailed([String])
    case fileSystemError(String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .invalidURL(url): "Invalid marketplace URL: \(url)"
        case let .insecureDownloadURL(url): "Plugin download URL must use HTTPS: \(url)"
        case let .httpError(statusCode, url): "HTTP \(statusCode) while fetching \(url)"
        case let .networkError(detail): "Marketplace network error: \(detail)"
        case let .invalidRegistryData(detail): "Invalid marketplace registry data: \(detail)"
        case let .unsupportedSchemaVersion(version): "Unsupported marketplace registry schema version: \(version)"
        case let .packageTooLarge(bytes, limit): "Downloaded plugin package (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case .emptyPackage: "Downloaded plugin package is empty."
        case let .invalidChecksum(checksum): "Invalid SHA-256 checksum format: \(checksum)"
        case let .checksumMismatch(expected, actual): "Plugin SHA-256 checksum mismatch (expected \(expected), got \(actual))."
        case let .allSourcesFailed(reasons): "Failed to fetch plugin marketplace registry: \(reasons.joined(separator: "; "))"
        case let .fileSystemError(detail): "Marketplace file operation failed: \(detail)"
        }
    }
}
