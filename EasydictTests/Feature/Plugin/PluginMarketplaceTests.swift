//
//  PluginMarketplaceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/29.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - PluginMarketplaceTests

@Suite("Plugin Marketplace Service")
struct PluginMarketplaceTests {
    // MARK: Internal

    @Test("Decodes registry.json with all fields and maps unknown categories to .other")
    func testRegistryDecoding() throws {
        let json = """
        {
          "schemaVersion": 1,
          "updatedAt": "2026-12-29T12:00:00Z",
          "plugins": [
            {
              "id": "com.example.translator",
              "name": "Example Translator",
              "description": "Fast neural translation plugin.",
              "author": "tisfeng",
              "version": "1.2.0",
              "apiVersion": 1,
              "category": "translation",
              "tags": ["ai", "translate"],
              "capabilities": ["translate", "stream"],
              "iconURL": "https://cdn.example.com/icon.png",
              "downloadURL": "https://cdn.example.com/example-1.2.0.edictplugin",
              "sha256": "\(Self.dummySHA256)",
              "homepage": "https://github.com/tisfeng/easydict-plugins",
              "permissionsSummary": {
                "network": ["https://api.example.com"],
                "requiresApiKey": true
              },
              "verified": true
            },
            {
              "id": "com.example.future",
              "name": "Future Plugin",
              "description": "Uses a future category.",
              "author": "community",
              "version": "0.1.0",
              "apiVersion": 1,
              "category": "experimental_category",
              "downloadURL": "https://cdn.example.com/future.edictplugin",
              "sha256": "\(Self.dummySHA256)"
            }
          ]
        }
        """

        let registry = try JSONDecoder().decode(PluginMarketplaceRegistry.self, from: Data(json.utf8))
        #expect(registry.schemaVersion == 1)
        #expect(registry.updatedAt == "2026-12-29T12:00:00Z")
        #expect(registry.plugins.count == 2)

        let first = registry.plugins[0]
        #expect(first.id == "com.example.translator")
        #expect(first.category == .translation)
        #expect(first.tags == ["ai", "translate"])
        #expect(first.capabilities == ["translate", "stream"])
        #expect(first.permissionsSummary.network == ["https://api.example.com"])
        #expect(first.permissionsSummary.requiresApiKey)
        #expect(first.verified)

        let second = registry.plugins[1]
        #expect(second.category == .other)
        #expect(second.tags.isEmpty)
        #expect(!second.verified)
        #expect(!second.permissionsSummary.requiresApiKey)
    }

    @Test("Falls back from primary registry URL to mirror URL and caches response to disk")
    func testPrimaryToMirrorFallbackAndDiskCache() async throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let primaryURL = try #require(URL(string: "https://primary.example.com/registry.json"))
        let mirrorURL = try #require(URL(string: "https://mirror.example.com/registry.json"))
        let registryData = try Self.makeRegistryJSONData(version: "1.5.0")

        let service = PluginMarketplaceService(
            registryURLs: [primaryURL, mirrorURL],
            pathManager: env.pathManager,
            transport: { url in
                if url == primaryURL {
                    return try (Data("server error".utf8), Self.httpResponse(url: url, statusCode: 503))
                }
                return try (registryData, Self.httpResponse(url: url, statusCode: 200))
            }
        )

        let result = try await service.fetchRegistry()
        #expect(!result.isFromCache)
        #expect(result.sourceURL == mirrorURL)
        #expect(result.registry.plugins.first?.version == "1.5.0")

        // Verify disk cache file was created at cache/plugins/registry.json.
        #expect(FileManager.default.fileExists(atPath: service.registryCacheFileURL.path))
        let cached = service.loadCachedRegistry()
        #expect(cached?.plugins.first?.version == "1.5.0")
    }

    @Test("Falls back to cached disk registry when all network sources fail")
    func testOfflineDiskCacheFallback() async throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let primaryURL = try #require(URL(string: "https://primary.example.com/registry.json"))
        let registryData = try Self.makeRegistryJSONData(version: "2.0.0")

        // Seed cache via a successful fetch first.
        let onlineService = PluginMarketplaceService(
            registryURLs: [primaryURL],
            pathManager: env.pathManager,
            transport: { url in
                try (registryData, Self.httpResponse(url: url, statusCode: 200))
            }
        )
        _ = try await onlineService.fetchRegistry()

        // Now simulate offline failure on all configured URLs.
        let offlineService = PluginMarketplaceService(
            registryURLs: [primaryURL],
            pathManager: env.pathManager,
            transport: { _ in
                throw URLError(.notConnectedToInternet)
            }
        )

        let fallback = try await offlineService.fetchRegistry()
        #expect(fallback.isFromCache)
        #expect(fallback.sourceURL == nil)
        #expect(fallback.registry.plugins.first?.version == "2.0.0")
    }

    @Test("downloadVerifiedPackage succeeds when SHA-256 matches and returns readable local archive")
    func testDownloadVerifiedPackageSHA256Match() async throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let archiveURL = try env.makeArchive(
            pluginID: "com.example.verified",
            version: "1.0.0",
            script: "async function translate(q) { return { text: q.text }; }"
        )
        let payload = try Data(contentsOf: archiveURL)
        let expectedSHA256 = PluginMarketplaceService.sha256Hex(of: payload)
        let entry = Self.makeEntry(
            id: "com.example.verified",
            downloadURL: "https://cdn.example.com/verified-1.0.0.edictplugin",
            sha256: expectedSHA256.uppercased() // Verify case-insensitive hex comparison
        )

        let service = PluginMarketplaceService(
            pathManager: env.pathManager,
            transport: { url in
                try (payload, Self.httpResponse(url: url, statusCode: 200))
            }
        )

        let downloadedURL = try await service.downloadVerifiedPackage(for: entry)
        defer { try? FileManager.default.removeItem(at: downloadedURL.deletingLastPathComponent()) }

        #expect(FileManager.default.fileExists(atPath: downloadedURL.path))
        #expect(downloadedURL.pathExtension == "edictplugin")
        let inspection = try env.manager.inspectPackage(at: downloadedURL)
        #expect(inspection.manifest.id == "com.example.verified")
        #expect(inspection.isArchive)
    }

    @Test("downloadVerifiedPackage rejects SHA-256 mismatch and cleans up temporary file")
    func testDownloadVerifiedPackageSHA256MismatchDeletesTempFile() async throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let payload = Data("tampered-plugin-bytes".utf8)
        let actualSHA = PluginMarketplaceService.sha256Hex(of: payload)
        let entry = Self.makeEntry(
            id: "com.example.tampered",
            downloadURL: "https://cdn.example.com/tampered.edictplugin",
            sha256: Self.dummySHA256
        )

        let isolatedTempRoot = env.root.appendingPathComponent("temp-check", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedTempRoot, withIntermediateDirectories: true)

        let service = PluginMarketplaceService(
            pathManager: env.pathManager,
            transport: { url in
                try (payload, Self.httpResponse(url: url, statusCode: 200))
            }
        )

        let tempFilesBefore = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        )

        do {
            _ = try await service.downloadVerifiedPackage(for: entry)
            Issue.record("Expected checksumMismatch error")
        } catch let error as PluginMarketplaceError {
            #expect(error == .checksumMismatch(expected: Self.dummySHA256, actual: actualSHA))
        }

        // Ensure no leftover easydict-marketplace-* temp directory was left behind.
        let tempFilesAfter = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        )
        let newMarketplaceDirs = tempFilesAfter
            .subtracting(tempFilesBefore)
            .filter { $0.hasPrefix("easydict-marketplace-") }
        #expect(newMarketplaceDirs.isEmpty)
    }

    @Test("downloadVerifiedPackage rejects non-HTTPS download URLs and oversized payloads")
    func testDownloadRejectsNonHTTPSAndOversizedPayloads() async throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let service = PluginMarketplaceService(
            pathManager: env.pathManager,
            maxPackageBytes: 128,
            transport: { url in
                try (Data(repeating: 0x41, count: 256), Self.httpResponse(url: url, statusCode: 200))
            }
        )

        let httpEntry = Self.makeEntry(
            id: "com.example.http",
            downloadURL: "http://insecure.example.com/plugin.edictplugin",
            sha256: Self.dummySHA256
        )
        await #expect(throws: PluginMarketplaceError.insecureDownloadURL(httpEntry.downloadURL)) {
            _ = try await service.downloadVerifiedPackage(for: httpEntry)
        }

        let fileEntry = Self.makeEntry(
            id: "com.example.file",
            downloadURL: "file:///tmp/plugin.edictplugin",
            sha256: Self.dummySHA256
        )
        await #expect(throws: PluginMarketplaceError.insecureDownloadURL(fileEntry.downloadURL)) {
            _ = try await service.downloadVerifiedPackage(for: fileEntry)
        }

        let oversizedEntry = Self.makeEntry(
            id: "com.example.oversized",
            downloadURL: "https://cdn.example.com/oversized.edictplugin",
            sha256: Self.dummySHA256
        )
        await #expect(throws: PluginMarketplaceError.packageTooLarge(bytes: 256, limit: 128)) {
            _ = try await service.downloadVerifiedPackage(for: oversizedEntry)
        }
    }

    @Test("hasUpdate compares semantic versions accurately")
    func testSemanticVersionHasUpdate() {
        let service = PluginMarketplaceService()

        #expect(service.hasUpdate(for: Self.makeEntry(version: "1.0.1"), installedVersion: "1.0.0"))
        #expect(service.hasUpdate(for: Self.makeEntry(version: "1.10.0"), installedVersion: "1.2.0"))
        #expect(service.hasUpdate(for: Self.makeEntry(version: "2.0.0"), installedVersion: "1.9.9"))
        #expect(service.hasUpdate(for: Self.makeEntry(version: "1.0.0"), installedVersion: "1.0.0-beta.1"))
        #expect(service.hasUpdate(for: Self.makeEntry(version: "1.0.0-beta.2"), installedVersion: "1.0.0-beta.1"))
        #expect(service.hasUpdate(for: Self.makeEntry(version: "v1.2.0"), installedVersion: "1.1.9"))

        #expect(!service.hasUpdate(for: Self.makeEntry(version: "1.0.0"), installedVersion: "1.0.0"))
        #expect(!service.hasUpdate(for: Self.makeEntry(version: "1.0.0"), installedVersion: "1.0.1"))
        #expect(!service.hasUpdate(for: Self.makeEntry(version: "1.0.0-beta.1"), installedVersion: "1.0.0"))
        #expect(!service.hasUpdate(for: Self.makeEntry(version: "invalid"), installedVersion: "1.0.0"))
    }

    // MARK: Private

    private static let dummySHA256 = String(repeating: "a", count: 64)

    private static func httpResponse(url: URL, statusCode: Int) throws -> HTTPURLResponse {
        try #require(
            HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )
        )
    }

    private static func makeEntry(
        id: String = "com.example.sample",
        version: String = "1.0.0",
        downloadURL: String = "https://cdn.example.com/sample.edictplugin",
        sha256: String = dummySHA256
    )
        -> PluginMarketplaceEntry {
        PluginMarketplaceEntry(
            id: id,
            name: "Sample Plugin",
            description: "Sample marketplace plugin",
            author: "tisfeng",
            version: version,
            apiVersion: 1,
            category: .translation,
            tags: ["sample"],
            capabilities: ["translate"],
            iconURL: nil,
            downloadURL: downloadURL,
            sha256: sha256,
            homepage: nil,
            permissionsSummary: PluginMarketplacePermissionsSummary(network: [], requiresApiKey: false),
            verified: true
        )
    }

    private static func makeRegistryJSONData(version: String) throws -> Data {
        let registry = PluginMarketplaceRegistry(
            schemaVersion: 1,
            updatedAt: "2026-12-29T12:00:00Z",
            plugins: [makeEntry(version: version)]
        )
        return try JSONEncoder().encode(registry)
    }
}
