//
//  LocalStorage.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/22.
//

import Defaults
import Foundation

// MARK: - LocalStorage

/// Local persistence layer for service metadata and usage stats.
@objc(EZLocalStorage)
final class LocalStorage: NSObject {
    // MARK: Lifecycle

    private override init() {
        let userDefaults = UserDefaults.standard
        self.userDefaults = userDefaults
        self.queryUsageStore = QueryUsageStore(userDefaults: userDefaults)
        super.init()
        if let domain = Bundle.main.bundleIdentifier {
            let snapshot = userDefaults.persistentDomain(forName: domain) ?? [:]
            for uuid in CodexConfigMigration.legacyUUIDs(in: snapshot) {
                Defaults[CodexAccessMode.key(uuid: uuid)] = .localCLI
            }
            for key in CodexConfigMigration.minimalEffortKeys(in: snapshot) {
                userDefaults.set(CodexReasoningEffort.low.rawValue, forKey: key)
            }
        }
        setup()
    }

    // MARK: Internal

    // MARK: Public API

    /// Disabled app trigger configurations for select-text.
    var selectTextTypeAppModelList: [AppTriggerConfig] {
        get {
            let storedArray = userDefaults.array(forKey: Constants.appModelTriggerListKey) as? [NSDictionary]
            let appModels = AppTriggerConfig.appModels(from: storedArray ?? [])

            if storedArray == nil {
                let keychainApp = AppTriggerConfig(appBundleID: "com.apple.keychainaccess", triggerType: [])
                return [keychainApp]
            }

            return appModels
        }
        set {
            let dictArray = AppTriggerConfig.dictionaryArray(from: newValue)
            userDefaults.set(dictArray, forKey: Constants.appModelTriggerListKey)
        }
    }

    var queryCharacterCount: Int {
        get { queryUsageStore.queryCharacterCount }
        set { queryUsageStore.queryCharacterCount = newValue }
    }

    @objc var queryCount: Int {
        get { queryUsageStore.queryCount }
        set { queryUsageStore.queryCount = newValue }
    }

    // MARK: Singleton

    /// Shared storage instance matching the Objective-C API.
    @objc
    static func shared() -> LocalStorage {
        if let instance = sharedInstance {
            return instance
        }
        let instance = LocalStorage()
        sharedInstance = instance
        return instance
    }

    /// Destroys the shared storage instance (used for testing or hard resets).
    @objc
    static func destroySharedInstance() {
        sharedInstance = nil
    }

    /// Returns added service type identifiers for the given window.
    /// - Parameter windowType: Window type to query.
    /// - Returns: Ordered service type identifiers.
    func allServiceTypes(_ windowType: EZWindowType) -> [String] {
        let allServiceTypesKey = serviceTypesKey(of: windowType)

        guard let storedTypes = userDefaults.array(forKey: allServiceTypesKey) as? [String] else {
            userDefaults.set(defaultServiceTypeIDs, forKey: allServiceTypesKey)
            return defaultServiceTypeIDs
        }

        return storedTypes
    }

    /// Persists ordered service type identifiers for the given window.
    /// - Parameters:
    ///   - allServiceTypes: Ordered service type identifiers.
    ///   - windowType: Target window type.
    func setAllServiceTypes(_ allServiceTypes: [String], windowType: EZWindowType) {
        let allServiceTypesKey = serviceTypesKey(of: windowType)
        userDefaults.set(allServiceTypes, forKey: allServiceTypesKey)
    }

    func availableServiceTypeIDs(windowType: EZWindowType) -> [String] {
        let addedServiceTypeIds = allServiceTypes(windowType)
        let savedServiceTypeIds = [EZWindowType.fixed, .main, .mini]
            .flatMap { allServiceTypes($0) }
        let allServiceTypeIds = QueryServiceFactory.shared.allServiceTypeIDs + savedServiceTypeIds
        var seenTypeIds = Set<String>()
        let uniqueTypeIds = allServiceTypeIds.filter {
            seenTypeIds.insert($0).inserted
        }

        return uniqueTypeIds.filter { typeId in
            guard let metadata = QueryServiceFactory.shared.metadata(withTypeId: typeId) else {
                return false
            }
            if metadata.allowsMultipleInstances, metadata.uuid.isEmpty {
                return true
            }
            return !containsServiceType(
                typeId,
                in: addedServiceTypeIds,
                metadata: metadata
            )
        }
    }

    @MainActor
    @discardableResult
    func addServiceType(_ serviceTypeId: String, windowType: EZWindowType) async -> Bool {
        guard !Task.isCancelled,
              let metadata = QueryServiceFactory.shared.metadata(withTypeId: serviceTypeId)
        else { return false }

        let modeKey = metadata.serviceType == .codexCLI ? CodexAccessMode.key(uuid: metadata.uuid) : nil
        let initialMode: CodexAccessMode?
        if let modeKey, !hasStoredAccessMode(modeKey) {
            // CLI discovery can block while the user's login shell runs.
            let hasCLI = await Task.detached(priority: .utility) {
                CodexCLIInstallation.detectBinaryPath() != nil
            }.value
            initialMode = hasCLI ? .localCLI : .managed
        } else {
            initialMode = nil
        }

        // Read both settings again after suspension so a concurrent addition or
        // manual mode change takes precedence.
        guard !Task.isCancelled else { return false }
        var serviceTypeIds = allServiceTypes(windowType)
        guard !containsServiceType(serviceTypeId, in: serviceTypeIds, metadata: metadata) else {
            return false
        }
        if let modeKey, let initialMode, !hasStoredAccessMode(modeKey) {
            // Persist before membership so startup migration sees an initialized instance.
            Defaults[modeKey] = initialMode
        }
        serviceTypeIds.append(serviceTypeId)
        setAllServiceTypes(serviceTypeIds, windowType: windowType)
        ensureServiceInfoForAddition(metadata: metadata, windowType: windowType)
        return true
    }

    @discardableResult
    func removeServiceType(_ serviceTypeId: String, windowType: EZWindowType) -> Bool {
        removeServiceType(serviceTypeId, windowType: windowType, allowRemovingLast: false)
    }

    @discardableResult
    func removeServiceType(
        _ serviceTypeId: String,
        windowType: EZWindowType,
        allowRemovingLast: Bool
    )
        -> Bool {
        let serviceTypeIds = allServiceTypes(windowType)
        guard allowRemovingLast || serviceTypeIds.count > 1 else {
            return false
        }

        let updatedServiceTypeIds = serviceTypeIds.filter { $0 != serviceTypeId }
        guard updatedServiceTypeIds.count != serviceTypeIds.count else {
            return false
        }
        guard allowRemovingLast || !updatedServiceTypeIds.isEmpty else {
            return false
        }

        setAllServiceTypes(updatedServiceTypeIds, windowType: windowType)
        return true
    }

    /// Returns configured services for the given window with persisted flags applied.
    /// - Parameter windowType: Target window type.
    /// - Returns: Service instances with persisted state applied.
    func allServices(_ windowType: EZWindowType) -> [QueryService] {
        let services = QueryServiceFactory.shared.services(fromTypes: allServiceTypes(windowType))
        services.forEach { updateServiceInfo($0, windowType: windowType) }
        return services
    }

    @objc
    func enabledServices(_ windowType: EZWindowType) -> [QueryService] {
        let typeIds = enabledServiceTypeIDs(windowType)
        var result: [QueryService] = []

        for typeId in typeIds {
            guard let service = QueryServiceFactory.shared.service(withTypeId: typeId) else {
                continue
            }
            updateServiceInfo(service, windowType: windowType)
            result.append(service)
        }
        return result
    }

    func enabledServiceTypeIDs(_ windowType: EZWindowType) -> [String] {
        allServiceTypes(windowType).filter { typeId in
            let identifier = ServiceIdentifier(typeId)
            let info = serviceInfo(
                withType: identifier.serviceType,
                serviceId: identifier.uuid,
                windowType: windowType
            )
            return info?.enabled == true
        }
    }

    func setServiceEnabled(_ enabled: Bool, serviceTypeId: String, windowType: EZWindowType) {
        let identifier = ServiceIdentifier(serviceTypeId)
        let info = serviceInfo(
            withType: identifier.serviceType,
            serviceId: identifier.uuid,
            windowType: windowType
        ) ??
            QueryServiceConfiguration(
                uuid: identifier.uuid,
                type: identifier.serviceType,
                enabled: enabled,
                enabledQuery: queryCount == 0,
                windowType: windowType
            )
        info.enabled = enabled
        setServiceInfo(info, windowType: windowType)
    }

    /// Returns a service instance with persisted flags applied.
    /// - Parameters:
    ///   - serviceTypeId: Service type identifier, possibly containing a UUID suffix.
    ///   - windowType: Target window type.
    /// - Returns: Configured service instance, or `nil` for unrecognized types.
    @objc
    func service(_ serviceTypeId: String, windowType: EZWindowType) -> QueryService? {
        guard let service = QueryServiceFactory.shared.service(withTypeId: serviceTypeId) else {
            assertionFailure("Unsupported service type: \(serviceTypeId)")
            logError("Unsupported service type: \(serviceTypeId)")
            return nil
        }
        updateServiceInfo(service, windowType: windowType)
        return service
    }

    /// Fetches persisted service info for a service type and id.
    /// - Parameters:
    ///   - type: Service type identifier.
    ///   - serviceId: Unique service identifier.
    ///   - windowType: Target window type.
    /// - Returns: Persisted service info when available.
    func serviceInfo(
        withType type: ServiceType,
        serviceId: String,
        windowType: EZWindowType
    )
        -> QueryServiceConfiguration? {
        guard let data = storedServiceInfoData(type: type, serviceId: serviceId, windowType: windowType) else {
            return nil
        }

        if let info = try? decoder.decode(QueryServiceConfiguration.self, from: data) {
            return normalized(info, fallbackType: type, serviceId: serviceId, windowType: windowType)
        }

        if let legacyInfo = decodeLegacyServiceInfo(
            from: data,
            fallbackType: type,
            serviceId: serviceId,
            windowType: windowType
        ) {
            return legacyInfo
        }

        return nil
    }

    /// Persists a service info record.
    /// - Parameters:
    ///   - serviceInfo: Service info to persist.
    ///   - windowType: Target window type.
    func setServiceInfo(_ serviceInfo: QueryServiceConfiguration, windowType: EZWindowType) {
        let normalizedInfo = normalized(
            serviceInfo,
            fallbackType: serviceInfo.type,
            serviceId: serviceInfo.uuid,
            windowType: windowType
        )

        guard let data = try? encoder.encode(normalizedInfo) else {
            return
        }

        let serviceInfoKey = key(
            forServiceType: normalizedInfo.type,
            serviceId: normalizedInfo.uuid,
            windowType: windowType
        )
        userDefaults.set(data, forKey: serviceInfoKey)
    }

    /// Persists a service's current state.
    /// - Parameters:
    ///   - service: Service whose state should be saved.
    ///   - windowType: Target window type.
    func setService(_ service: QueryService, windowType: EZWindowType) {
        let serviceInfo = QueryServiceConfiguration.serviceInfo(with: service)
        setServiceInfo(serviceInfo, windowType: windowType)
    }

    /// Updates query enablement for a service.
    /// - Parameters:
    ///   - enabledQuery: Whether the service is allowed to query.
    ///   - serviceType: Service type identifier.
    ///   - serviceId: Unique service identifier.
    ///   - windowType: Target window type.
    func setEnabledQuery(_ enabledQuery: Bool, serviceType: ServiceType, serviceId: String, windowType: EZWindowType) {
        let info = serviceInfo(withType: serviceType, serviceId: serviceId, windowType: windowType) ??
            QueryServiceConfiguration(
                uuid: serviceId,
                type: serviceType,
                enabled: true,
                enabledQuery: enabledQuery,
                windowType: windowType
            )

        info.enabledQuery = enabledQuery
        setServiceInfo(info, windowType: windowType)
    }

    @objc
    func increaseQueryCount(_ queryText: String) {
        queryUsageStore.increaseQueryCount(queryText)
    }

    @objc
    func increaseQueryService(_ service: QueryService) {
        queryUsageStore.increaseQueryService(service)
    }

    func hasFreeQuotaLeft(_ service: QueryService) -> Bool {
        queryUsageStore.hasFreeQuotaLeft(service)
    }

    func isNewUser() -> Bool {
        queryUsageStore.isNewUser()
    }

    // MARK: Private

    private static var sharedInstance: LocalStorage?

    private let userDefaults: UserDefaults
    private let queryUsageStore: QueryUsageStore
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private let defaultServiceTypeIDs: [String] = [
        ServiceType.youdao.rawValue,
        ServiceType.deepL.rawValue,
        ServiceType.builtInAI.rawValue,
    ]

    private func hasStoredAccessMode(_ key: Defaults.Key<CodexAccessMode>) -> Bool {
        guard let domain = Bundle.main.bundleIdentifier else {
            return userDefaults.object(forKey: key.name) != nil
        }
        return userDefaults.persistentDomain(forName: domain)?[key.name] != nil
    }

    /// Ensures all known services have stored defaults for each window type.
    private func setup() {
        let allWindowTypes: [EZWindowType] = [.mini, .fixed, .main]

        for windowType in allWindowTypes {
            let serviceTypeIds = allServiceTypes(windowType)

            for serviceTypeId in serviceTypeIds {
                let identifier = ServiceIdentifier(serviceTypeId)

                if serviceInfo(
                    withType: identifier.serviceType,
                    serviceId: identifier.uuid,
                    windowType: windowType
                ) == nil {
                    let serviceInfo = QueryServiceConfiguration(
                        uuid: identifier.uuid,
                        type: identifier.serviceType,
                        enabled: true,
                        enabledQuery: queryCount == 0,
                        windowType: windowType
                    )

                    serviceInfo.enabled = defaultServiceTypeIDs.contains(identifier.serviceType.rawValue)
                    setServiceInfo(serviceInfo, windowType: windowType)
                }
            }
        }
    }

    /// Applies persisted flags to a live service instance.
    /// - Parameters:
    ///   - service: Service to update.
    ///   - windowType: Window the service belongs to.
    private func updateServiceInfo(_ service: QueryService, windowType: EZWindowType) {
        let info = serviceInfo(withType: service.serviceType(), serviceId: service.uuid, windowType: windowType)
        service.windowType = windowType
        service.uuid = info?.uuid ?? service.uuid
        service.enabled = info?.enabled ?? true
        // The enabledQuery setter persists the value using the service's window and UUID.
        service.enabledQuery = info?.enabledQuery ?? true
    }

    /// Builds the UserDefaults key for a service instance.
    /// - Parameters:
    ///   - serviceType: Base service type.
    ///   - serviceId: Unique service identifier.
    ///   - windowType: Window scope.
    /// - Returns: Namespaced storage key.
    private func key(forServiceType serviceType: ServiceType, serviceId: String, windowType: EZWindowType) -> String {
        let baseType = ServiceIdentifier(serviceType.rawValue).serviceType.rawValue
        if serviceId.isEmpty {
            return "\(Constants.serviceInfoStorageKey)-\(baseType)-\(windowType.rawValue)"
        }
        return "\(Constants.serviceInfoStorageKey)-\(baseType)-\(serviceId)-\(windowType.rawValue)"
    }

    /// Builds the UserDefaults key for persisted service order.
    /// - Parameter windowType: Window scope.
    /// - Returns: Namespaced storage key.
    private func serviceTypesKey(of windowType: EZWindowType) -> String {
        "\(Constants.allServiceTypesKey)-\(windowType.rawValue)"
    }

    private func defaultEnabledOnAddition(for metadata: QueryServiceMetadata) -> Bool {
        metadata.apiKeyRequirement != .agentCLI
    }

    private func ensureServiceInfoForAddition(metadata: QueryServiceMetadata, windowType: EZWindowType) {
        let shouldEnableOnAddition = defaultEnabledOnAddition(for: metadata)
        if let existingInfo = serviceInfo(
            withType: metadata.serviceType,
            serviceId: metadata.uuid,
            windowType: windowType
        ) {
            // Re-adding a previously disabled non-CLI service turns it back on
            // while preserving its persisted query setting and other configuration.
            if shouldEnableOnAddition, !existingInfo.enabled {
                existingInfo.enabled = true
                setServiceInfo(existingInfo, windowType: windowType)
            }
            return
        }

        // Newly added non-CLI services are enabled by default and ready to query;
        // CLI services remain disabled until the user accepts their risk notice.
        let serviceInfo = QueryServiceConfiguration(
            uuid: metadata.uuid,
            type: metadata.serviceType,
            enabled: shouldEnableOnAddition,
            enabledQuery: true,
            windowType: windowType
        )
        setServiceInfo(serviceInfo, windowType: windowType)
    }

    private func containsServiceType(
        _ serviceTypeId: String,
        in serviceTypeIds: [String],
        metadata: QueryServiceMetadata
    )
        -> Bool {
        serviceTypeIds.contains { existingTypeId in
            if existingTypeId == serviceTypeId {
                return true
            }
            guard !metadata.allowsMultipleInstances else {
                return false
            }
            return ServiceIdentifier(existingTypeId).serviceType == metadata.serviceType
        }
    }

    /// Retrieves persisted service info data with backward-compatible keys.
    /// - Parameters:
    ///   - type: Service type identifier.
    ///   - serviceId: Service UUID.
    ///   - windowType: Window scope.
    /// - Returns: Stored data when available.
    private func storedServiceInfoData(type: ServiceType, serviceId: String, windowType: EZWindowType) -> Data? {
        let baseKey = key(forServiceType: type, serviceId: serviceId, windowType: windowType)
        return userDefaults.data(forKey: baseKey)
    }

    /// Attempts to decode legacy JSON payloads saved by MJExtension.
    /// - Parameters:
    ///   - data: Raw JSON data.
    ///   - fallbackType: Service type to use when missing.
    ///   - serviceId: Service UUID.
    ///   - windowType: Window scope.
    /// - Returns: Normalized service info when decoding succeeds.
    private func decodeLegacyServiceInfo(
        from data: Data,
        fallbackType: ServiceType,
        serviceId: String,
        windowType: EZWindowType
    )
        -> QueryServiceConfiguration? {
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let typeRaw = jsonObject["type"] as? String ?? fallbackType.rawValue
        let legacyUUID = jsonObject["uuid"] as? String ?? serviceId
        let enabled = jsonObject["enabled"] as? Bool ?? true
        let enabledQuery = jsonObject["enabledQuery"] as? Bool ?? true
        let windowValue = jsonObject["windowType"] as? Int ?? windowType.rawValue

        let info = QueryServiceConfiguration(
            uuid: legacyUUID,
            type: ServiceType(rawValue: typeRaw),
            enabled: enabled,
            enabledQuery: enabledQuery,
            windowType: EZWindowType(rawValue: windowValue) ?? windowType
        )

        return normalized(info, fallbackType: fallbackType, serviceId: serviceId, windowType: windowType)
    }

    /// Normalizes service info to ensure base type, window type, and UUID are present.
    /// - Parameters:
    ///   - info: Raw service info object.
    ///   - fallbackType: Service type to apply when missing.
    ///   - serviceId: Service UUID to apply when missing.
    ///   - windowType: Window scope to apply.
    /// - Returns: Normalized service info.
    private func normalized(
        _ info: QueryServiceConfiguration,
        fallbackType: ServiceType,
        serviceId: String,
        windowType: EZWindowType
    )
        -> QueryServiceConfiguration {
        let baseType = ServiceIdentifier(info.type.rawValue).serviceType
        let normalizedUUID = info.uuid.isEmpty ? serviceId : info.uuid

        let normalizedInfo = QueryServiceConfiguration(
            uuid: normalizedUUID,
            type: baseType,
            enabled: info.enabled,
            enabledQuery: info.enabledQuery,
            windowType: windowType
        )

        return normalizedInfo
    }
}

// MARK: - Constants

private enum Constants {
    static let serviceInfoStorageKey = "kServiceInfoStorageKey"
    static let allServiceTypesKey = "kAllServiceTypesKey"
    static let appModelTriggerListKey = "kAppModelTriggerListKey"
}
