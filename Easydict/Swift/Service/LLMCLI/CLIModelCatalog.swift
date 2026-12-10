//
//  CLIModelCatalog.swift
//  Easydict
//

import Combine
import Foundation

// MARK: - CLIReasoningEffort

/// Canonical reasoning effort utilities shared across all CLI services.
///
/// Retired levels (`minimal`) and inherited external config markers (`default`)
/// are stripped and never surfaced. Unless the user explicitly selects a supported
/// level, Easydict defaults to the lowest supported tier for the selected model.
enum CLIReasoningEffort {
    // MARK: Internal

    /// Canonical tier order from lightest/fastest to deepest. Zero `minimal`.
    static let orderedTiers = ["none", "low", "medium", "high", "xhigh", "max", "ultra"]

    /// Standard preset used when a CLI does not advertise per-model effort levels.
    static let fallbackEfforts = ["low", "medium", "high", "xhigh", "max"]

    /// Normalizes, deduplicates, strips retired values, and orders raw effort strings.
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
    ///
    /// Returns `nil` when the model does not support reasoning (`supported` is empty).
    static func resolvedEffort(saved: String, supported: [String]) -> String? {
        let available = normalizedEfforts(supported)
        guard !available.isEmpty else { return nil }
        let candidate = saved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !candidate.isEmpty,
           candidate != "default",
           candidate != "minimal",
           available.contains(candidate) {
            return candidate
        }
        return available.first
    }

    /// Returns the localized UI label for a reasoning effort tier.
    static func localizedTitle(for effort: String) -> String {
        switch effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "none":
            String(localized: "service.cli.effort.none")
        case "low":
            String(localized: "service.cli.effort.low")
        case "medium":
            String(localized: "service.cli.effort.medium")
        case "high":
            String(localized: "service.cli.effort.high")
        case "xhigh":
            String(localized: "service.cli.effort.xhigh")
        case "max":
            String(localized: "service.cli.effort.max")
        case "ultra":
            String(localized: "service.cli.effort.ultra")
        default:
            effort.capitalized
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
        displayName: String? = nil,
        supportedReasoningEfforts: [String] = [],
        isDefault: Bool = false,
        supportsImages: Bool = true
    ) {
        self.id = id
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.displayName = trimmedName.isEmpty ? id : trimmedName
        self.supportedReasoningEfforts = CLIReasoningEffort.normalizedEfforts(supportedReasoningEfforts)
        self.isDefault = isDefault
        self.supportsImages = supportsImages
    }

    // MARK: Internal

    let id: String
    let displayName: String
    let supportedReasoningEfforts: [String]
    let isDefault: Bool
    let supportsImages: Bool

    var supportsReasoning: Bool {
        !supportedReasoningEfforts.isEmpty
    }
}

// MARK: - CLIModelCatalogSnapshot

/// Persisted snapshot of models discovered from a local CLI.
struct CLIModelCatalogSnapshot: Codable, Sendable {
    // MARK: Lifecycle

    init(models: [CLIModel], defaultModelID: String? = nil, fetchedAt: Date? = Date()) {
        self.models = models.map {
            CLIModel(
                id: $0.id,
                displayName: $0.displayName,
                supportedReasoningEfforts: $0.supportedReasoningEfforts,
                isDefault: $0.isDefault,
                supportsImages: $0.supportsImages
            )
        }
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

/// Manages cached and live-discovered model catalogs per CLI provider.
///
/// Serves cached or fallback models immediately for zero-latency settings and menu
/// rendering, refreshes stale catalogs automatically (24h TTL for enabled services),
/// and allows manual refresh from Settings.
final class CLIModelCatalogStore: ObservableObject, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        providerID: String,
        cacheURL: URL,
        fallbackModels: [CLIModel],
        fetcher: @escaping @Sendable () async throws -> CLIModelCatalogSnapshot,
        isEnabled: @escaping @Sendable () -> Bool = { false }
    ) {
        self.providerID = providerID
        self.cacheURL = cacheURL
        self.fallbackModels = fallbackModels
        self.fetcher = fetcher
        self.isEnabled = isEnabled

        if let cached = Self.loadCache(from: cacheURL), !cached.models.isEmpty {
            self._models = Published(initialValue: cached.models)
            self._lastUpdated = Published(initialValue: cached.fetchedAt)
            snapshotLock.withLock { self.snapshotCache = cached }
        } else {
            let fallbackSnapshot = CLIModelCatalogSnapshot(models: fallbackModels, fetchedAt: nil)
            self._models = Published(initialValue: fallbackModels)
            self._lastUpdated = Published(initialValue: nil)
            snapshotLock.withLock { self.snapshotCache = fallbackSnapshot }
        }
    }

    // MARK: Internal

    static let staleAge: TimeInterval = 24 * 60 * 60

    @Published private(set) var models: [CLIModel]
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?

    let providerID: String
    let fallbackModels: [CLIModel]

    var resolvedDefaultModelID: String? {
        let snapshot = snapshotLock.withLock { snapshotCache }
        if let explicitDefault = snapshot.defaultModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitDefault.isEmpty {
            return explicitDefault
        }
        return snapshot.models.first(where: \.isDefault)?.id
    }

    var defaultModelTitle: String {
        guard let identifier = resolvedDefaultModelID, !identifier.isEmpty else {
            return String(localized: "service.cli.model.default")
        }
        return String(
            format: String(localized: "service.cli.model.default_value %@"),
            title(for: identifier)
        )
    }

    var currentModelsSnapshot: [CLIModel] {
        snapshotLock.withLock { snapshotCache.models }
    }

    func model(for identifier: String) -> CLIModel? {
        let currentModels = currentModelsSnapshot
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard let resolvedDefaultModelID, !resolvedDefaultModelID.isEmpty else { return nil }
            return currentModels.first { $0.id == resolvedDefaultModelID }
        }
        return currentModels.first { $0.id == trimmed }
    }

    func title(for identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return defaultModelTitle
        }
        return model(for: trimmed)?.displayName ?? trimmed
    }

    /// Starts the daily background refresh timer (first check fires shortly after launch).
    @MainActor
    func startAutomaticRefresh() {
        guard automaticRefreshTimer == nil else { return }
        let timer = Timer(
            fire: Date(timeIntervalSinceNow: 5),
            interval: 60 * 60,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAutomaticallyIfNeeded()
            }
        }
        automaticRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Stops automatic refresh and cancels any in-flight refresh task.
    @MainActor
    func stopAutomaticRefresh() {
        automaticRefreshTimer?.invalidate()
        automaticRefreshTimer = nil
        refreshTask?.cancel()
    }

    /// Refreshes the catalog if there is no cache yet or the cached snapshot is older than `maxAge`.
    @MainActor
    func refreshIfStale(maxAge: TimeInterval = CLIModelCatalogStore.staleAge) async {
        let isStale = lastUpdated.map { Date().timeIntervalSince($0) >= maxAge } ?? true
        guard isStale else { return }
        await refresh()
    }

    /// Fetches fresh models from the CLI and persists them atomically to disk.
    @MainActor
    func refresh(force _: Bool = true) async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        isRefreshing = true
        lastError = nil

        let fetcher = fetcher
        let cacheURL = cacheURL
        let providerID = providerID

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
                try Self.saveCache(normalized, to: cacheURL)
                guard let self else { return }
                snapshotLock.withLock { self.snapshotCache = normalized }
                models = normalized.models
                lastUpdated = normalized.fetchedAt
                lastError = nil
                NotificationCenter.default.post(
                    name: .cliModelsDidChange,
                    object: nil,
                    userInfo: [UserInfoKey.serviceType: providerID]
                )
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

    private let cacheURL: URL
    private let fetcher: @Sendable () async throws -> CLIModelCatalogSnapshot
    private let isEnabled: @Sendable () -> Bool
    private let snapshotLock = NSLock()
    private var snapshotCache = CLIModelCatalogSnapshot(models: [], fetchedAt: nil)
    @MainActor private var refreshTask: Task<(), Never>?
    @MainActor private var automaticRefreshTimer: Timer?

    private static func loadCache(from url: URL) -> CLIModelCatalogSnapshot? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(CLIModelCatalogSnapshot.self, from: data),
              !snapshot.models.isEmpty
        else { return nil }
        return CLIModelCatalogSnapshot(
            models: snapshot.models,
            defaultModelID: snapshot.defaultModelID,
            fetchedAt: snapshot.fetchedAt
        )
    }

    private static func saveCache(_ snapshot: CLIModelCatalogSnapshot, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: url, options: .atomic)
    }

    @MainActor
    private func refreshAutomaticallyIfNeeded() async {
        guard automaticRefreshTimer != nil, isEnabled() else { return }
        await refreshIfStale()
    }
}
