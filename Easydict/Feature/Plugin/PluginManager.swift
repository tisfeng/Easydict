//
//  PluginManager.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginInvocationSource

/// Identifies the caller entry point for a plugin query so authorization rules
/// (enabled state and external-API blocking) are enforced consistently.
enum PluginInvocationSource: String, Codable, Equatable, Sendable {
    /// User explicitly clicked, expanded, or retried the plugin card in a query window.
    case manualQuery
    /// Triggered automatically (e.g. selection auto-translate or window auto-query).
    case automaticQuery
    /// Triggered explicitly by the user from Settings (e.g. Validate / Test button).
    case settingsValidation
    /// Triggered via Easydict's local HTTP server (`VaporServer` / `LocalAPIService`).
    case externalAPI
    /// Triggered via Easydict's native CLI server (`CLIServer` / `LocalAPIService`).
    case cli
    /// Triggered via text replacement (`ActionManager`).
    case textReplacement
}

// MARK: - PluginAuthorizationError

enum PluginAuthorizationError: Error, LocalizedError, Equatable, Sendable {
    case allPluginsDisabled
    case pluginNotInstalled(pluginID: String)
    case pluginDisabled(pluginID: String)
    case unauthorizedInvocationSource(pluginID: String, source: PluginInvocationSource)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .allPluginsDisabled:
            "All plugins are currently disabled."
        case let .pluginNotInstalled(pluginID):
            "Plugin '\(pluginID)' is not installed."
        case let .pluginDisabled(pluginID):
            "Plugin '\(pluginID)' is disabled."
        case let .unauthorizedInvocationSource(pluginID, source):
            "Plugin '\(pluginID)' cannot be invoked from '\(source.rawValue)'."
        }
    }
}

// MARK: - PluginManagerError

enum PluginManagerError: Error, LocalizedError, Equatable, Sendable {
    case pluginNotFound(String)
    case missingApproval(String)
    case scriptLoadFailed(String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .pluginNotFound(pluginID):
            "Plugin '\(pluginID)' was not found."
        case let .missingApproval(reason):
            reason
        case let .scriptLoadFailed(detail):
            detail
        }
    }
}

// MARK: - PluginManager

/// Coordinates plugin installation, registry persistence, options, Keychain secrets,
/// execution authorization, logging, and dynamic `QueryServiceFactory` registration.
final class PluginManager: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        pathManager: AppPathManager = .current,
        secretStore: PluginSecretStoring = KeychainPluginSecretStore(),
        storage: PluginStorage? = nil,
        hostCapabilities: PluginHostCapabilities = PluginHostCapabilities(),
        runtime: PluginRuntimeManaging? = nil,
        serviceFactory: QueryServiceFactory = .shared,
        notificationCenter: NotificationCenter = .default,
        limits: PluginInstallLimits = .default
    ) {
        self.pathManager = pathManager
        self.secretStore = secretStore
        self.storage = storage ?? PluginStorage(pathManager: pathManager)
        self.hostCapabilities = hostCapabilities
        self.serviceFactory = serviceFactory
        self.notificationCenter = notificationCenter
        self.registry = PluginRegistry(pathManager: pathManager)
        self.optionsStore = PluginOptionsStore(pathManager: pathManager)
        self.installer = PluginInstaller(pathManager: pathManager, limits: limits)
        self.logger = PluginLogger(pathManager: pathManager)

        if let runtime {
            self.runtime = runtime
            self.snapshot = registry.load()
        } else {
            let httpClient = PluginHTTPClient(secretStore: secretStore)
            let weakBox = WeakPluginManagerBox()
            let fallbackLogger = logger
            self.runtime = PluginRuntimeManager(
                httpClient: httpClient,
                secretStore: secretStore,
                storage: self.storage,
                hostCapabilities: hostCapabilities,
                logHandler: { level, pluginID, message in
                    if let manager = weakBox.manager {
                        manager.writeRedactedLog(level: level, pluginID: pluginID, message: message)
                    } else {
                        fallbackLogger.log(level: level, pluginID: pluginID, message: message)
                    }
                }
            )
            self.snapshot = registry.load()
            weakBox.manager = self
        }
    }

    // MARK: Internal

    static let shared = PluginManager()

    let secretStore: PluginSecretStoring
    let storage: PluginStorage
    let hostCapabilities: PluginHostCapabilities
    let optionsStore: PluginOptionsStore
    let installer: PluginInstaller
    let logger: PluginLogger
    let runtime: PluginRuntimeManaging

    var disableAllPlugins: Bool {
        lock.withLock { snapshot.disableAllPlugins }
    }

    var installedPlugins: [PluginRecord] {
        lock.withLock { snapshot.plugins }
    }

    func plugin(id: String) -> PluginRecord? {
        lock.withLock { snapshot.plugins.first { $0.id == id } }
    }

    func plugin(forServiceType serviceType: ServiceType) -> PluginRecord? {
        lock.withLock { snapshot.plugins.first { $0.serviceType == serviceType } }
    }

    /// Loads persisted registry state and synchronizes dynamic services in `QueryServiceFactory`.
    func loadInstalledPlugins() {
        lock.withLock {
            snapshot = registry.load()
        }
        syncRegisteredServices()
    }

    func inspectPackage(at sourceURL: URL) throws -> PluginPackageInspection {
        try installer.inspectPackage(at: sourceURL)
    }

    /// Installs or manually updates a `.edictplugin` archive.
    /// Newly installed plugins default to `enabled = false`.
    /// Manual same-ID updates preserve existing `enabled` state,
    /// non-secret options, and Keychain secrets.
    @discardableResult
    func installArchive(
        at archiveURL: URL,
        approvedNetworkScopes: Set<PluginNetworkScope> = [.publicHTTPS],
        approvedDirectSecretRead: Bool = false,
        approvedBuiltInServices: Bool = false
    ) throws
        -> PluginRecord {
        let inspection = try installer.inspectPackage(at: archiveURL)
        try verifyPermissionApprovals(
            manifest: inspection.manifest,
            approvedNetworkScopes: approvedNetworkScopes,
            approvedDirectSecretRead: approvedDirectSecretRead,
            approvedBuiltInServices: approvedBuiltInServices
        )

        let (manifest, transaction) = try installer.installArchiveWithTransaction(at: archiveURL)
        do {
            let record = try recordInstallation(
                manifest: manifest,
                sourceKind: .archive,
                approvedNetworkScopes: approvedNetworkScopes,
                approvedDirectSecretRead: approvedDirectSecretRead,
                approvedBuiltInServices: approvedBuiltInServices
            )
            transaction.commit()
            return record
        } catch {
            do {
                try transaction.rollback()
            } catch let rollbackError {
                throw PluginInstallError.fileSystemError(
                    "Installation failed (\(error.localizedDescription)) and rollback also failed (\(rollbackError.localizedDescription))."
                )
            }
            throw error
        }
    }

    /// Loads or updates a plugin directly from a local development folder (Developer Mode hot-reload link).
    /// Rejects symlinks, invalid manifests, or missing approvals without mutating existing records.
    @discardableResult
    func loadDevelopmentFolder(
        at folderURL: URL,
        approvedNetworkScopes: Set<PluginNetworkScope> = [.publicHTTPS],
        approvedDirectSecretRead: Bool = false,
        approvedBuiltInServices: Bool = false
    ) throws
        -> PluginRecord {
        let standardizedURL = folderURL.standardizedFileURL
        let manifest = try installer.validateDevelopmentFolder(at: standardizedURL)
        try verifyPermissionApprovals(
            manifest: manifest,
            approvedNetworkScopes: approvedNetworkScopes,
            approvedDirectSecretRead: approvedDirectSecretRead,
            approvedBuiltInServices: approvedBuiltInServices
        )

        return try recordInstallation(
            manifest: manifest,
            sourceKind: .developmentFolder(path: standardizedURL.path),
            approvedNetworkScopes: approvedNetworkScopes,
            approvedDirectSecretRead: approvedDirectSecretRead,
            approvedBuiltInServices: approvedBuiltInServices
        )
    }

    /// Re-reads and re-validates a plugin's manifest and files from disk, refreshing its registration
    /// while preserving enabled state, automatic query consent, options, and Keychain secrets.
    @discardableResult
    func reloadPlugin(pluginID: String) throws -> PluginRecord {
        guard let existing = plugin(id: pluginID) else {
            throw PluginManagerError.pluginNotFound(pluginID)
        }

        let rootURL = packageRootURL(for: existing)
        let manifest = try installer.validateDevelopmentFolder(at: rootURL)
        guard manifest.id == existing.id else {
            throw PluginInstallError.invalidManifest(
                "Reloaded manifest id '\(manifest.id)' does not match installed plugin id '\(existing.id)'."
            )
        }

        try verifyPermissionApprovals(
            manifest: manifest,
            approvedNetworkScopes: existing.approvedNetworkScopeSet,
            approvedDirectSecretRead: existing.approvedDirectSecretRead,
            approvedBuiltInServices: existing.approvedBuiltInServices
        )

        let updated = try lock.withLock { () -> PluginRecord in
            var candidate = snapshot
            guard let index = candidate.plugins.firstIndex(where: { $0.id == pluginID }) else {
                throw PluginManagerError.pluginNotFound(pluginID)
            }
            var record = candidate.plugins[index]
            record.manifest = manifest
            record.updatedAt = Date()
            record.knownSecretKeys = Array(
                Set(record.knownSecretKeys).union(manifest.secretOptionFields.map(\.key))
            ).sorted()
            candidate.plugins[index] = record
            try registry.save(candidate)
            snapshot = candidate
            return record
        }

        PluginIconCache.shared.invalidateAll()
        syncRegisteredServices()
        postPluginsDidChange(serviceType: updated.serviceType.rawValue)
        return updated
    }

    func setEnabled(_ enabled: Bool, pluginID: String) throws {
        let serviceType = try lock.withLock { () -> String in
            var candidate = snapshot
            guard let index = candidate.plugins.firstIndex(where: { $0.id == pluginID }) else {
                throw PluginManagerError.pluginNotFound(pluginID)
            }
            candidate.plugins[index].enabled = enabled
            candidate.plugins[index].updatedAt = Date()
            try registry.save(candidate)
            snapshot = candidate
            return candidate.plugins[index].serviceType.rawValue
        }
        postPluginsDidChange(serviceType: serviceType)
    }

    func setDisableAllPlugins(_ disabled: Bool) throws {
        try lock.withLock {
            var candidate = snapshot
            candidate.disableAllPlugins = disabled
            try registry.save(candidate)
            snapshot = candidate
        }
        postPluginsDidChange()
    }

    /// Uninstalls a plugin: removes installed package code (never deletes an external dev folder),
    /// revokes execution authorization, unregisters from `QueryServiceFactory`, and optionally purges
    /// `PluginData/`, Keychain secrets, and plugin logs.
    func uninstallPlugin(pluginID: String, purgeData: Bool = false) throws {
        let removed: PluginRecord = try lock.withLock {
            var candidate = snapshot
            guard let index = candidate.plugins.firstIndex(where: { $0.id == pluginID }) else {
                throw PluginManagerError.pluginNotFound(pluginID)
            }
            let record = candidate.plugins.remove(at: index)
            try registry.save(candidate)
            snapshot = candidate
            return record
        }

        if !removed.isDevelopmentFolder {
            try installer.removeInstalledPackage(pluginID: pluginID)
        }

        if purgeData {
            try optionsStore.removePluginData(pluginID: pluginID)
            let secretKeys = Array(
                Set(removed.knownSecretKeys).union(removed.manifest.secretOptionFields.map(\.key))
            ).sorted()
            try secretStore.removeAllSecrets(pluginID: pluginID, keys: secretKeys)
            logger.removeLogs(pluginID: pluginID)
        }

        PluginIconCache.shared.invalidateAll()
        syncRegisteredServices()
        postPluginsDidChange(serviceType: removed.serviceType.rawValue)
    }

    // MARK: - Options & Secrets

    func options(for pluginID: String) -> [String: PluginOptionValue] {
        guard let record = plugin(id: pluginID) else { return [:] }
        return optionsStore.resolvedOptions(for: record.manifest)
    }

    func setOption(_ value: PluginOptionValue?, key: String, pluginID: String) throws {
        guard let record = plugin(id: pluginID) else {
            throw PluginManagerError.pluginNotFound(pluginID)
        }
        try optionsStore.setOption(value, key: key, for: record.manifest)
        postPluginsDidChange(serviceType: record.serviceType.rawValue)
    }

    func setSecret(_ value: String?, key: String, pluginID: String) throws {
        guard let record = plugin(id: pluginID) else {
            throw PluginManagerError.pluginNotFound(pluginID)
        }
        guard record.manifest.secretOptionFields.contains(where: { $0.key == key }) else {
            throw PluginOptionsStoreError.unknownOption(key: key)
        }
        if let value, !value.isEmpty {
            try secretStore.setSecret(value, pluginID: pluginID, key: key)
        } else {
            try secretStore.removeSecret(pluginID: pluginID, key: key)
        }
        postPluginsDidChange(serviceType: record.serviceType.rawValue)
    }

    func hasSecret(key: String, pluginID: String) -> Bool {
        secretStore.hasSecret(pluginID: pluginID, key: key)
    }

    // MARK: - Authorization & Execution Support

    /// Returns runtime permissions for `record`, stripping built-in service access unless explicitly approved.
    func effectivePermissions(for record: PluginRecord) -> PluginPermissions {
        let base = record.manifest.permissions ?? PluginPermissions()
        guard !record.approvedBuiltInServices else {
            return base
        }
        return PluginPermissions(
            network: base.network,
            secrets: base.secrets,
            storage: base.storage,
            clipboard: base.clipboard,
            context: base.context,
            ui: base.ui,
            services: nil,
            allowAllBuiltInServices: false,
            vocabulary: base.vocabulary
        )
    }

    /// Evaluates whether `pluginID` is authorized to execute for `source`.
    func canExecute(
        pluginID: String,
        source: PluginInvocationSource
    )
        -> Result<PluginRecord, PluginAuthorizationError> {
        let (allDisabled, record) = lock.withLock {
            (snapshot.disableAllPlugins, snapshot.plugins.first { $0.id == pluginID })
        }

        guard !allDisabled else {
            return .failure(.allPluginsDisabled)
        }
        guard let record else {
            return .failure(.pluginNotInstalled(pluginID: pluginID))
        }
        guard record.enabled else {
            return .failure(.pluginDisabled(pluginID: pluginID))
        }

        switch source {
        case .automaticQuery, .manualQuery, .settingsValidation:
            return .success(record)
        case .cli, .externalAPI, .textReplacement:
            return .failure(.unauthorizedInvocationSource(pluginID: pluginID, source: source))
        }
    }

    func packageRootURL(for record: PluginRecord) -> URL {
        switch record.sourceKind {
        case .archive:
            pathManager.pluginDirectory(for: record.id)
        case let .developmentFolder(path):
            URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    func script(for pluginID: String) throws -> String {
        guard let record = plugin(id: pluginID) else {
            throw PluginManagerError.pluginNotFound(pluginID)
        }
        let scriptURL = try resolveSafeRegularFile(
            relativePath: record.manifest.main,
            in: packageRootURL(for: record)
        )
        do {
            return try String(contentsOf: scriptURL, encoding: .utf8)
        } catch {
            throw PluginManagerError.scriptLoadFailed(error.localizedDescription)
        }
    }

    func iconURL(for pluginID: String) -> URL? {
        guard let record = plugin(id: pluginID),
              let iconRelativePath = record.manifest.icon
        else {
            return nil
        }
        return try? resolveSafeRegularFile(
            relativePath: iconRelativePath,
            in: packageRootURL(for: record)
        )
    }

    func serviceIcon(for pluginID: String) -> ServiceIcon {
        if let iconURL = iconURL(for: pluginID),
           (try? PluginIconValidator.validatePNG(at: iconURL)) != nil {
            return .plugin(iconURL)
        }
        return .system(ServiceIcon.defaultPluginFallbackSymbol)
    }

    func writeRedactedLog(level: String, pluginID: String, message: String) {
        var secretsToRedact: [String] = []
        if let record = plugin(id: pluginID) {
            for field in record.manifest.secretOptionFields {
                if let value = try? secretStore.secret(pluginID: pluginID, key: field.key), !value.isEmpty {
                    secretsToRedact.append(value)
                }
            }
        }
        logger.log(level: level, pluginID: pluginID, message: message, redactedValues: secretsToRedact)
    }

    /// Synchronizes all installed plugins into `QueryServiceFactory` as dynamic services.
    func syncRegisteredServices() {
        let (records, previousTypes) = lock.withLock {
            (snapshot.plugins, registeredServiceTypes)
        }

        let serviceRecords = records.filter { $0.manifest.primaryService != nil }
        let currentTypes = Set(serviceRecords.map(\.serviceType))
        for removedType in previousTypes.subtracting(currentTypes) {
            serviceFactory.unregisterDynamicService(serviceType: removedType)
        }

        for record in serviceRecords {
            let pluginID = record.id
            let displayName = record.manifest.primaryService?.name ?? record.manifest.name
            let registration = DynamicServiceRegistration(
                serviceType: record.serviceType,
                title: displayName,
                apiKeyRequirement: record.manifest.apiKeyRequirement,
                isStream: record.manifest.primaryService?.isStreaming ?? false,
                allowsMultipleInstances: false,
                makeService: { [weak self] in
                    PluginQueryService(
                        pluginID: pluginID,
                        pluginManager: self ?? .shared
                    )
                }
            )
            serviceFactory.registerDynamicService(registration)
        }

        lock.withLock {
            registeredServiceTypes = currentTypes
        }
    }

    // MARK: - Open .edictplugin URL Hook (for Wave 2 UI)

    /// Records a pending `.edictplugin` URL opened via Finder / macOS LaunchServices and posts
    /// `.openPluginPackage` so the Settings UI can present the install confirmation sheet.
    func handleOpenedPluginPackageURL(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "edictplugin" else {
            return
        }
        lock.withLock {
            pendingOpenedPackageURLs.append(url)
        }
        notificationCenter.post(
            name: .openPluginPackage,
            object: self,
            userInfo: [UserInfoKey.pluginPackageURL: url]
        )
    }

    /// Drains any `.edictplugin` URLs received before UI observers were attached.
    func consumePendingOpenedPackageURLs() -> [URL] {
        lock.withLock {
            let urls = pendingOpenedPackageURLs
            pendingOpenedPackageURLs.removeAll()
            return urls
        }
    }

    // MARK: Private

    private let pathManager: AppPathManager
    private let registry: PluginRegistry
    private let serviceFactory: QueryServiceFactory
    private let notificationCenter: NotificationCenter

    private let lock = NSLock()
    private var snapshot: PluginRegistrySnapshot
    private var registeredServiceTypes: Set<ServiceType> = []
    private var pendingOpenedPackageURLs: [URL] = []
}

// MARK: - Internal Helpers

extension PluginManager {
    /// Installs or updates a plain plugin folder by validating and atomically copying it into
    /// internal `Plugins/<plugin-id>/` so deleting the original external folder never breaks the plugin.
    /// Newly installed plugins default to `enabled = false`.
    @discardableResult
    func installFolder(
        from folderURL: URL,
        approvedNetworkScopes: Set<PluginNetworkScope> = [.publicHTTPS],
        approvedDirectSecretRead: Bool = false,
        approvedBuiltInServices: Bool = false
    ) throws
        -> PluginRecord {
        let standardizedURL = folderURL.standardizedFileURL
        let manifestPreview = try installer.validateDevelopmentFolder(at: standardizedURL)
        try verifyPermissionApprovals(
            manifest: manifestPreview,
            approvedNetworkScopes: approvedNetworkScopes,
            approvedDirectSecretRead: approvedDirectSecretRead,
            approvedBuiltInServices: approvedBuiltInServices
        )

        let (manifest, transaction) = try installer.installFolderWithTransaction(from: standardizedURL)
        do {
            let record = try recordInstallation(
                manifest: manifest,
                sourceKind: .archive,
                approvedNetworkScopes: approvedNetworkScopes,
                approvedDirectSecretRead: approvedDirectSecretRead,
                approvedBuiltInServices: approvedBuiltInServices
            )
            transaction.commit()
            return record
        } catch {
            do {
                try transaction.rollback()
            } catch let rollbackError {
                throw PluginInstallError.fileSystemError(
                    "Installation failed (\(error.localizedDescription)) and rollback also failed (\(rollbackError.localizedDescription))."
                )
            }
            throw error
        }
    }

    /// Synchronizes plugin enablement when a plugin service is toggled from a window's service list.
    /// Enabling in any window enables the plugin; disabling disables the plugin only when no window
    /// still has the service enabled in `serviceStore`.
    func syncEnabledState(
        forServiceType serviceType: ServiceType,
        enabledInWindow: Bool,
        serviceStore: ServiceStore = .shared
    ) throws {
        guard serviceType.isPlugin, let record = plugin(forServiceType: serviceType) else {
            return
        }
        if enabledInWindow {
            if !record.enabled {
                try setEnabled(true, pluginID: record.id)
            }
        } else if !serviceStore.isServiceEnabledInAnyWindow(serviceType), record.enabled {
            try setEnabled(false, pluginID: record.id)
        }
    }

    /// Updates plugin enablement and mirrors the new state into every query window in `serviceStore`
    /// where the plugin service is present.
    func setEnabledSyncingServiceStore(
        _ enabled: Bool,
        pluginID: String,
        serviceStore: ServiceStore = .shared
    ) throws {
        try setEnabled(enabled, pluginID: pluginID)
        if let record = plugin(id: pluginID), record.manifest.primaryService != nil {
            serviceStore.setServiceEnabledAcrossWindows(enabled, serviceType: record.serviceType)
        }
    }

    private func resolveSafeRegularFile(relativePath: String, in rawRootURL: URL) throws -> URL {
        let fileManager = FileManager.default
        let rootAttrs: [FileAttributeKey: Any]
        do {
            rootAttrs = try fileManager.attributesOfItem(atPath: rawRootURL.path)
        } catch {
            throw PluginManagerError.scriptLoadFailed(error.localizedDescription)
        }
        guard (rootAttrs[.type] as? FileAttributeType) == .typeDirectory else {
            throw PluginManagerError.scriptLoadFailed(
                "Plugin package root '\(rawRootURL.lastPathComponent)' must be a regular directory (symlinks are forbidden)."
            )
        }

        let resolvedRoot = rawRootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"

        let rawCandidate = rawRootURL.appendingPathComponent(relativePath, isDirectory: false)
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fileManager.attributesOfItem(atPath: rawCandidate.path)
        } catch {
            throw PluginManagerError.scriptLoadFailed(error.localizedDescription)
        }
        guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
            throw PluginManagerError
                .scriptLoadFailed("Plugin file '\(relativePath)' must be a regular file (symlinks are forbidden).")
        }

        let resolvedCandidate = rawCandidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedCandidate.path.hasPrefix(rootPrefix) else {
            throw PluginManagerError.scriptLoadFailed("Plugin file '\(relativePath)' escapes package root.")
        }
        return resolvedCandidate
    }

    private func verifyPermissionApprovals(
        manifest: PluginManifest,
        approvedNetworkScopes: Set<PluginNetworkScope>,
        approvedDirectSecretRead: Bool,
        approvedBuiltInServices: Bool
    ) throws {
        let requestedScopes = manifest.requestedNetworkScopes
        if requestedScopes.contains(.loopback), !approvedNetworkScopes.contains(.loopback) {
            throw PluginManagerError.missingApproval(
                "Plugin '\(manifest.id)' requires explicit user approval for loopback network access."
            )
        }
        if requestedScopes.contains(.intranet), !approvedNetworkScopes.contains(.intranet) {
            throw PluginManagerError.missingApproval(
                "Plugin '\(manifest.id)' requires explicit user approval for intranet network access."
            )
        }
        if manifest.requiresDirectSecretRead, !approvedDirectSecretRead {
            throw PluginManagerError.missingApproval(
                "Plugin '\(manifest.id)' requires explicit user approval for direct secret reading."
            )
        }
        if manifest.requiresBuiltInServicesPermission, !approvedBuiltInServices {
            throw PluginManagerError.missingApproval(
                "Plugin '\(manifest.id)' requires explicit user approval for built-in service access."
            )
        }
    }

    private func recordInstallation(
        manifest: PluginManifest,
        sourceKind: PluginSourceKind,
        approvedNetworkScopes: Set<PluginNetworkScope>,
        approvedDirectSecretRead: Bool,
        approvedBuiltInServices: Bool
    ) throws
        -> PluginRecord {
        let now = Date()
        let savedRecord = try lock.withLock { () -> PluginRecord in
            var candidate = snapshot
            if let index = candidate.plugins.firstIndex(where: { $0.id == manifest.id }) {
                var existing = candidate.plugins[index]
                existing.manifest = manifest
                existing.sourceKind = sourceKind
                existing.updatedAt = now
                existing.approvedNetworkScopes = Array(approvedNetworkScopes.union([.publicHTTPS]))
                    .sorted { $0.rawValue < $1.rawValue }
                existing.approvedDirectSecretRead = approvedDirectSecretRead
                existing.approvedBuiltInServices = approvedBuiltInServices
                existing.knownSecretKeys = Array(
                    Set(existing.knownSecretKeys).union(manifest.secretOptionFields.map(\.key))
                ).sorted()
                candidate.plugins[index] = existing
                try registry.save(candidate)
                snapshot = candidate
                return existing
            } else {
                // Newly installed plugins default to enabled = false.
                let newRecord = PluginRecord(
                    manifest: manifest,
                    sourceKind: sourceKind,
                    installedAt: now,
                    updatedAt: now,
                    enabled: false,
                    approvedNetworkScopes: Array(approvedNetworkScopes),
                    approvedDirectSecretRead: approvedDirectSecretRead,
                    approvedBuiltInServices: approvedBuiltInServices
                )
                candidate.plugins.append(newRecord)
                try registry.save(candidate)
                snapshot = candidate
                return newRecord
            }
        }

        PluginIconCache.shared.invalidateAll()
        syncRegisteredServices()
        postPluginsDidChange(serviceType: savedRecord.serviceType.rawValue)
        return savedRecord
    }

    private func postPluginsDidChange(serviceType: String = "") {
        notificationCenter.post(name: .pluginsDidChange, object: self)
        if !serviceType.isEmpty {
            notificationCenter.postServiceUpdateNotification(serviceType: serviceType)
        }
    }
}

// MARK: - WeakPluginManagerBox

private final class WeakPluginManagerBox: @unchecked Sendable {
    weak var manager: PluginManager?
}
