//
//  CLIModelCatalog.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/11.
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Foundation

// MARK: - CLIReasoningEffort

/// Canonical reasoning effort utilities shared across all CLI services.
enum CLIReasoningEffort {
    // MARK: Internal

    static let orderedTiers = ["none", "low", "medium", "high", "xhigh", "max", "ultra"]
    static let fallbackEfforts = ["low", "medium", "high", "xhigh", "max"]

    /// Normalizes, deduplicates, strips retired (`minimal`) and inherited (`default`) entries, and orders tiers.
    static func normalizedEfforts(_ rawEfforts: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawEfforts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty,
                  trimmed != "default",
                  trimmed != "minimal",
                  seen.insert(trimmed).inserted
            else { continue }
            result.append(trimmed)
        }
        return result.sorted { sortKey(for: $0) < sortKey(for: $1) }
    }

    /// Resolves `saved` against `supported` tiers, falling back to the lowest tier.
    static func resolvedEffort(saved: String, supported: [String]) -> String? {
        guard !supported.isEmpty else { return nil }
        let candidate = saved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !candidate.isEmpty,
           candidate != "default",
           candidate != "minimal",
           supported.contains(candidate) {
            return candidate
        }
        return supported.first
    }

    /// Returns the localized UI label for a reasoning effort tier.
    static func localizedTitle(for effort: String) -> String {
        switch effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "none": I18nHelper.localizedString("service.cli.effort.none")
        case "low": I18nHelper.localizedString("service.cli.effort.low")
        case "medium": I18nHelper.localizedString("service.cli.effort.medium")
        case "high": I18nHelper.localizedString("service.cli.effort.high")
        case "xhigh": I18nHelper.localizedString("service.cli.effort.xhigh")
        case "max": I18nHelper.localizedString("service.cli.effort.max")
        case "ultra": I18nHelper.localizedString("service.cli.effort.ultra")
        default: effort.capitalized
        }
    }

    // MARK: Private

    private static func sortKey(for effort: String) -> (Int, String) {
        if let index = orderedTiers.firstIndex(of: effort) {
            return (index, effort)
        }
        return (Int.max, effort)
    }
}

// MARK: - CLIModel

/// Unified metadata for one model exposed by a local LLM CLI.
struct CLIModel: Codable, Hashable, Sendable, Identifiable {
    // MARK: Lifecycle

    init(
        id: String,
        name: String? = nil,
        aliases: [String] = [],
        supportedReasoningEfforts: [String] = [],
        isDefault: Bool = false,
        supportsFastMode: Bool = false,
        supportsImages: Bool = true
    ) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.supportedReasoningEfforts = CLIReasoningEffort.normalizedEfforts(supportedReasoningEfforts)
        self.isDefault = isDefault
        self.supportsFastMode = supportsFastMode
        self.supportsImages = supportsImages
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        let rawEfforts = try container.decodeIfPresent([String].self, forKey: .supportedReasoningEfforts) ?? []
        self.supportedReasoningEfforts = CLIReasoningEffort.normalizedEfforts(rawEfforts)
        self.isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        self.supportsFastMode = try container.decodeIfPresent(Bool.self, forKey: .supportsFastMode)
        self.supportsImages = try container.decodeIfPresent(Bool.self, forKey: .supportsImages) ?? true
    }

    // MARK: Internal

    let id: String
    let name: String?
    let aliases: [String]
    let supportedReasoningEfforts: [String]
    let isDefault: Bool
    let supportsFastMode: Bool?
    let supportsImages: Bool
}

// MARK: - CLIModelCatalogSnapshot

/// Persisted snapshot of models discovered from a local CLI.
struct CLIModelCatalogSnapshot: Codable, Sendable {
    // MARK: Lifecycle

    init(models: [CLIModel], defaultModelID: String? = nil, fetchedAt: Date? = Date()) {
        self.models = models
        let trimmedDefault = defaultModelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.defaultModelID = trimmedDefault.isEmpty ? nil : trimmedDefault
        self.fetchedAt = fetchedAt
    }

    // MARK: Internal

    let models: [CLIModel]
    let defaultModelID: String?
    let fetchedAt: Date?
}

// MARK: - CLIModelCatalogStore

/// Manages cached and live-discovered model catalogs per CLI provider off the main thread.
final class CLIModelCatalogStore: ObservableObject, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        providerID: String,
        cacheURL: URL,
        fallbackModels: [CLIModel],
        fetcher: @escaping @Sendable () async throws -> CLIModelCatalogSnapshot,
        isEnabled: @escaping @MainActor @Sendable () -> Bool = { false }
    ) {
        self.providerID = providerID
        self.cacheURL = cacheURL
        self.fetcher = fetcher
        self.isEnabled = isEnabled

        let fallbackSnapshot = CLIModelCatalogSnapshot(models: fallbackModels, fetchedAt: nil)
        self._models = Published(initialValue: fallbackModels)
        self._lastUpdated = Published(initialValue: nil)
        self.state = IndexedState(snapshot: fallbackSnapshot)

        self.initialCacheLoadTask = Task.detached(priority: .utility) { [weak self] in
            guard let cached = Self.loadCache(from: cacheURL) else { return }
            await self?.applyCachedSnapshot(cached)
        }
    }

    // MARK: Internal

    static let staleAge: TimeInterval = 24 * 60 * 60

    @Published private(set) var models: [CLIModel]
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?

    let providerID: String

    var resolvedDefaultModelID: String? {
        stateLock.withLock { state.defaultModelID }
    }

    var defaultModelTitle: String {
        guard lastUpdated != nil, let identifier = resolvedDefaultModelID, !identifier.isEmpty else {
            return I18nHelper.localizedString("service.cli.model.default")
        }
        return String(
            format: I18nHelper.localizedString("service.cli.model.default_value %@"),
            displayName(for: identifier)
        )
    }

    func displayName(for identifier: String) -> String {
        guard providerID == ServiceType.gitHubCopilot.rawValue else { return identifier }
        // Copilot stores Fusion as "auto" and still reports its name as "Auto" over RPC.
        if identifier == "auto" || identifier == "fusion" { return "Copilot Fusion" }
        guard let name = model(for: identifier)?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return identifier }
        return name
    }

    func ensureCacheLoaded() async {
        await initialCacheLoadTask?.value
    }

    func model(for identifier: String) -> CLIModel? {
        stateLock.withLock { state.model(for: identifier) }
    }

    @MainActor
    func startAutomaticRefresh() {
        guard automaticRefreshTimer == nil else { return }
        let timer = Timer(fire: Date(timeIntervalSinceNow: 5), interval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAutomaticallyIfNeeded()
            }
        }
        automaticRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor
    func stopAutomaticRefresh() {
        automaticRefreshTimer?.invalidate()
        automaticRefreshTimer = nil
        refreshTask?.cancel()
    }

    @MainActor
    func refreshIfStale(maxAge: TimeInterval = CLIModelCatalogStore.staleAge) async {
        let isStale = lastUpdated.map { Date().timeIntervalSince($0) >= maxAge } ?? true
        // Older Copilot caches still have usable IDs if refreshing names fails.
        let needsNames = providerID == ServiceType.gitHubCopilot.rawValue && models.allSatisfy { $0.name == nil }
        guard isStale || needsNames else { return }
        await refresh()
    }

    /// Fetches fresh models from the CLI, publishes immediately, and persists off-main.
    @MainActor
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        isRefreshing = true
        lastError = nil

        let fetcher = fetcher
        let cacheURL = cacheURL
        let task = Task { [weak self] in
            defer {
                self?.isRefreshing = false
                self?.refreshTask = nil
            }
            do {
                let rawSnapshot = try await fetcher()
                try Task.checkCancellation()
                guard !rawSnapshot.models.isEmpty else { return }
                let normalized = CLIModelCatalogSnapshot(
                    models: rawSnapshot.models,
                    defaultModelID: rawSnapshot.defaultModelID,
                    fetchedAt: rawSnapshot.fetchedAt ?? Date()
                )
                self?.publish(normalized)
                Task.detached(priority: .utility) {
                    try? Self.saveCache(normalized, to: cacheURL)
                }
            } catch is CancellationError {
                return
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
        refreshTask = task
        await task.value
    }

    // MARK: Private

    private struct IndexedState {
        // MARK: Lifecycle

        init(snapshot: CLIModelCatalogSnapshot) {
            var map: [String: CLIModel] = [:]
            for item in snapshot.models {
                map[item.id] = item
                for alias in item.aliases where map[alias] == nil {
                    map[alias] = item
                }
            }
            self.byKey = map
            if let explicit = snapshot.defaultModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                self.defaultModelID = map[explicit]?.id ?? explicit
            } else {
                self.defaultModelID = snapshot.models.first(where: \.isDefault)?.id
            }
            self.snapshot = snapshot
        }

        // MARK: Internal

        let snapshot: CLIModelCatalogSnapshot
        let defaultModelID: String?
        let byKey: [String: CLIModel]

        func model(for identifier: String) -> CLIModel? {
            let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return defaultModelID.flatMap { byKey[$0] }
            }
            return byKey[trimmed]
        }
    }

    private let cacheURL: URL
    private let fetcher: @Sendable () async throws -> CLIModelCatalogSnapshot
    private let isEnabled: @MainActor @Sendable () -> Bool
    private var initialCacheLoadTask: Task<(), Never>?
    private let stateLock = NSLock()
    private var state: IndexedState
    @MainActor private var refreshTask: Task<(), Never>?
    @MainActor private var automaticRefreshTimer: Timer?

    private static func loadCache(from url: URL) -> CLIModelCatalogSnapshot? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(CLIModelCatalogSnapshot.self, from: data),
              snapshot.fetchedAt != nil,
              !snapshot.models.isEmpty
        else { return nil }
        return snapshot
    }

    private static func saveCache(_ snapshot: CLIModelCatalogSnapshot, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: url, options: .atomic)
    }

    @MainActor
    private func applyCachedSnapshot(_ cached: CLIModelCatalogSnapshot) {
        guard lastUpdated == nil else { return }
        publish(cached)
        // Older Copilot catalogs only included explicit model preferences.
        if providerID == ServiceType.gitHubCopilot.rawValue, resolvedDefaultModelID == nil {
            lastUpdated = nil
        }
    }

    @MainActor
    private func publish(_ snapshot: CLIModelCatalogSnapshot) {
        stateLock.withLock { state = IndexedState(snapshot: snapshot) }
        models = snapshot.models
        // Keep pre-speed catalogs usable while scheduling their normal refresh immediately.
        lastUpdated = snapshot.models.first?.supportsFastMode == nil ? nil : snapshot.fetchedAt
        lastError = nil
        NotificationCenter.default.post(
            name: .cliModelsDidChange,
            object: nil,
            userInfo: [UserInfoKey.serviceType: providerID]
        )
    }

    @MainActor
    private func refreshAutomaticallyIfNeeded() async {
        guard automaticRefreshTimer != nil, isEnabled() else { return }
        await refreshIfStale()
    }
}
