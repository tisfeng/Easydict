//
//  PluginMarketplaceService.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/29.
//  Copyright © 2026 izual. All rights reserved.
//

import CryptoKit
import Foundation

// MARK: - PluginMarketplaceTransport

/// Injectable HTTP transport closure returning raw response data and `HTTPURLResponse`.
typealias PluginMarketplaceTransport = @Sendable (URL) async throws -> (Data, HTTPURLResponse)

// MARK: - PluginMarketplaceService

/// Fetches, caches, and verifies plugin packages from the Easydict plugin marketplace registry.
final class PluginMarketplaceService: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        registryURLs: [URL] = PluginMarketplaceService.defaultRegistryURLs,
        pathManager: AppPathManager = .current,
        fileManager: FileManager = .default,
        maxPackageBytes: Int = PluginMarketplaceService.defaultMaxPackageBytes,
        transport: PluginMarketplaceTransport? = nil
    ) {
        self.registryURLs = registryURLs
        self.pathManager = pathManager
        self.fileManager = fileManager
        self.maxPackageBytes = maxPackageBytes
        self.transport = transport ?? Self.makeDefaultTransport(maxBytes: maxPackageBytes)
    }

    // MARK: Internal

    static let shared = PluginMarketplaceService()

    static let defaultMaxPackageBytes = 10 * 1024 * 1024

    static let defaultRegistryURLs: [URL] = [
        "https://raw.githubusercontent.com/tisfeng/easydict-plugins/main/registry/registry.json",
        "https://cdn.jsdelivr.net/gh/tisfeng/easydict-plugins@main/registry/registry.json",
    ].compactMap(URL.init(string:))

    var registryCacheFileURL: URL {
        pathManager.pluginCacheDirectory.appendingPathComponent("registry.json", isDirectory: false)
    }

    /// Compares two semantic version strings (e.g. `1.2.3`, `1.2.3-beta.1`, optional leading `v`).
    static func compareSemanticVersions(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let left = SemanticVersion(lhs), let right = SemanticVersion(rhs) else {
            return nil
        }
        if left < right { return .orderedAscending }
        if left > right { return .orderedDescending }
        return .orderedSame
    }

    /// Computes lowercase hex-encoded SHA-256 digest of `data`.
    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Loads the last successfully cached marketplace registry from disk, if present and valid.
    func loadCachedRegistry() -> PluginMarketplaceRegistry? {
        let cacheURL = registryCacheFileURL
        guard fileManager.fileExists(atPath: cacheURL.path),
              let data = try? Data(contentsOf: cacheURL)
        else {
            return nil
        }
        return try? decodeAndValidateRegistry(from: data)
    }

    /// Fetches `registry.json` from configured URLs (primary -> mirror), caching successful responses
    /// atomically to disk and falling back to the cached registry if all network sources fail.
    func fetchRegistry() async throws -> PluginMarketplaceFetchResult {
        var failureReasons: [String] = []

        for url in registryURLs {
            guard isValidHTTPSURL(url) else {
                failureReasons.append("Non-HTTPS registry URL: \(url.absoluteString)")
                continue
            }

            do {
                let (data, response) = try await transport(url)
                guard (200 ..< 300).contains(response.statusCode) else {
                    failureReasons.append("HTTP \(response.statusCode) from \(url.absoluteString)")
                    continue
                }
                let registry = try decodeAndValidateRegistry(from: data)
                try? persistRegistryCache(data)
                return PluginMarketplaceFetchResult(
                    registry: registry,
                    sourceURL: url,
                    isFromCache: false
                )
            } catch {
                failureReasons.append("\(url.absoluteString): \(error.localizedDescription)")
            }
        }

        if let cached = loadCachedRegistry() {
            return PluginMarketplaceFetchResult(
                registry: cached,
                sourceURL: nil,
                isFromCache: true
            )
        }

        throw PluginMarketplaceError.allSourcesFailed(failureReasons)
    }

    /// Downloads a `.edictplugin` package to a temporary file, enforces HTTPS and the 10 MB size cap,
    /// verifies its SHA-256 digest against `entry.sha256`, and deletes the temp file on any mismatch.
    func downloadVerifiedPackage(for entry: PluginMarketplaceEntry) async throws -> URL {
        guard let url = URL(string: entry.downloadURL), isValidHTTPSURL(url) else {
            throw PluginMarketplaceError.insecureDownloadURL(entry.downloadURL)
        }

        let expectedHash = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isValidSHA256Hex(expectedHash) else {
            throw PluginMarketplaceError.invalidChecksum(entry.sha256)
        }

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(url)
        } catch let error as PluginMarketplaceError {
            throw error
        } catch {
            throw PluginMarketplaceError.networkError(error.localizedDescription)
        }

        guard (200 ..< 300).contains(response.statusCode) else {
            throw PluginMarketplaceError.httpError(statusCode: response.statusCode, url: url.absoluteString)
        }
        guard !data.isEmpty else {
            throw PluginMarketplaceError.emptyPackage
        }
        guard data.count <= maxPackageBytes else {
            throw PluginMarketplaceError.packageTooLarge(bytes: data.count, limit: maxPackageBytes)
        }

        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("easydict-marketplace-\(UUID().uuidString)", isDirectory: true)
        let safeID = AppPathManager.isSafePluginID(entry.id) ? entry.id : "plugin"
        let tempFileURL = tempDir.appendingPathComponent("\(safeID).edictplugin", isDirectory: false)

        do {
            try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try data.write(to: tempFileURL, options: .atomic)
        } catch {
            try? fileManager.removeItem(at: tempDir)
            throw PluginMarketplaceError.fileSystemError(error.localizedDescription)
        }

        let actualHash = Self.sha256Hex(of: data)
        guard actualHash == expectedHash else {
            try? fileManager.removeItem(at: tempFileURL)
            try? fileManager.removeItem(at: tempDir)
            throw PluginMarketplaceError.checksumMismatch(expected: expectedHash, actual: actualHash)
        }

        return tempFileURL
    }

    /// Returns `true` if `entry.version` is strictly newer than `installedVersion` using semantic versioning.
    func hasUpdate(for entry: PluginMarketplaceEntry, installedVersion: String) -> Bool {
        guard let comparison = Self.compareSemanticVersions(entry.version, installedVersion) else {
            return false
        }
        return comparison == .orderedDescending
    }

    // MARK: Private

    private let registryURLs: [URL]
    private let pathManager: AppPathManager
    private let fileManager: FileManager
    private let maxPackageBytes: Int
    private let transport: PluginMarketplaceTransport

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    private static func makeDefaultTransport(maxBytes: Int) -> PluginMarketplaceTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)

        return { url in
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.cachePolicy = .reloadIgnoringLocalCacheData

            let (bytes, response) = try await session.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw PluginMarketplaceError.networkError("Non-HTTP response from \(url.absoluteString)")
            }
            if httpResponse.expectedContentLength > Int64(maxBytes) {
                throw PluginMarketplaceError.packageTooLarge(
                    bytes: Int(min(httpResponse.expectedContentLength, Int64(Int.max))),
                    limit: maxBytes
                )
            }

            var data = Data()
            if httpResponse.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(httpResponse.expectedContentLength), maxBytes))
            }
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    throw PluginMarketplaceError.packageTooLarge(bytes: data.count, limit: maxBytes)
                }
            }
            return (data, httpResponse)
        }
    }

    private func isValidHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty
        else {
            return false
        }
        return true
    }

    private func decodeAndValidateRegistry(from data: Data) throws -> PluginMarketplaceRegistry {
        let registry: PluginMarketplaceRegistry
        do {
            registry = try JSONDecoder().decode(PluginMarketplaceRegistry.self, from: data)
        } catch {
            throw PluginMarketplaceError.invalidRegistryData(error.localizedDescription)
        }
        guard registry.schemaVersion == PluginMarketplaceRegistry.supportedSchemaVersion else {
            throw PluginMarketplaceError.unsupportedSchemaVersion(registry.schemaVersion)
        }
        return registry
    }

    private func persistRegistryCache(_ data: Data) throws {
        try pathManager.ensureDirectoryExists(at: pathManager.pluginCacheDirectory)
        try data.write(to: registryCacheFileURL, options: .atomic)
    }
}

// MARK: - SemanticVersion

private struct SemanticVersion: Comparable {
    // MARK: Lifecycle

    init?(_ rawString: String) {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip optional build metadata (+build).
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreSegments = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !coreSegments.isEmpty, coreSegments.count <= 3 else { return nil }

        var parsedCore: [Int] = []
        for segment in coreSegments {
            guard !segment.isEmpty, segment.allSatisfy(\.isNumber), let value = Int(segment) else {
                return nil
            }
            parsedCore.append(value)
        }
        while parsedCore.count < 3 {
            parsedCore.append(0)
        }

        self.major = parsedCore[0]
        self.minor = parsedCore[1]
        self.patch = parsedCore[2]

        if parts.count == 2 {
            let prereleaseString = String(parts[1])
            guard !prereleaseString.isEmpty else { return nil }
            let identifiers = prereleaseString.split(separator: ".", omittingEmptySubsequences: false)
            guard identifiers.allSatisfy({ !$0.isEmpty }) else { return nil }
            self.prerelease = identifiers.map(String.init)
        } else {
            self.prerelease = []
        }
    }

    // MARK: Internal

    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Per SemVer 2.0.0: a normal version has higher precedence than a pre-release version.
        if lhs.prerelease.isEmpty, rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0 ..< count {
            let leftID = lhs.prerelease[index]
            let rightID = rhs.prerelease[index]
            if leftID == rightID { continue }

            let leftNum = Int(leftID)
            let rightNum = Int(rightID)
            switch (leftNum, rightNum) {
            case let (leftValue?, rightValue?):
                return leftValue < rightValue
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return leftID < rightID
            }
        }

        return lhs.prerelease.count < rhs.prerelease.count
    }
}
