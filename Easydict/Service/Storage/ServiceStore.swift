//
//  ServiceStore.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/22.
//

import Foundation

// MARK: - ServiceStore

/// Persists per-window service order, membership and configuration.
final class ServiceStore {
    // MARK: Lifecycle

    init(
        userDefaults: UserDefaults = .standard,
        serviceFactory: QueryServiceFactory = .shared
    ) {
        self.userDefaults = userDefaults
        self.serviceFactory = serviceFactory
        setup()
    }

    // MARK: Internal

    static let shared = ServiceStore()

    @MainActor private(set) lazy var httpTranslationAccess = HTTPTranslationAccess(
        defaults: userDefaults,
        domain: Bundle.main.bundleIdentifier ?? AppConstants.bundleID,
        savedIDs: serviceIDsAcrossWindows()
    )

    /// Returns added service type identifiers for the given window.
    /// - Parameter windowType: Window type to query.
    /// - Returns: Ordered service type identifiers.
    func allServiceTypes(_ windowType: QueryWindowType) -> [String] {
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
    @MainActor
    func setAllServiceTypes(_ allServiceTypes: [String], windowType: QueryWindowType) {
        let allServiceTypesKey = serviceTypesKey(of: windowType)
        userDefaults.set(allServiceTypes, forKey: allServiceTypesKey)
        refreshCustomOpenAINames()
        httpTranslationAccess.refresh(savedIDs: serviceIDsAcrossWindows())
    }

    /// Keep duplicates so each caller can apply its own ordering and membership rules.
    func serviceIDsAcrossWindows(mainFirst: Bool = false) -> [String] {
        let windows: [QueryWindowType] = mainFirst ? [.main, .fixed, .mini] : [.fixed, .main, .mini]
        return windows.flatMap { allServiceTypes($0) }
    }

    func refreshCustomOpenAINames() {
        CustomOpenAIService.updateNameNumbers(for: serviceIDsAcrossWindows(mainFirst: true))
    }

    func availableServiceTypeIDs(windowType: QueryWindowType) -> [String] {
        let addedServiceTypeIds = allServiceTypes(windowType)
        let savedServiceTypeIds = serviceIDsAcrossWindows()
        let allServiceTypeIds = serviceFactory.allServiceTypeIDs + savedServiceTypeIds
        var seenTypeIds = Set<String>()
        let uniqueTypeIds = allServiceTypeIds.filter {
            seenTypeIds.insert($0).inserted
        }

        return uniqueTypeIds.filter { typeId in
            guard let metadata = serviceFactory.metadata(withTypeId: typeId) else {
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
    func addServiceType(_ serviceTypeId: String, windowType: QueryWindowType) -> Bool {
        guard let metadata = serviceFactory.metadata(withTypeId: serviceTypeId) else { return false }

        var serviceTypeIds = allServiceTypes(windowType)
        guard !containsServiceType(serviceTypeId, in: serviceTypeIds, metadata: metadata) else {
            return false
        }
        serviceTypeIds.append(serviceTypeId)
        setAllServiceTypes(serviceTypeIds, windowType: windowType)
        ensureServiceInfoForAddition(metadata: metadata, windowType: windowType)
        return true
    }

    func enabledServices(_ windowType: QueryWindowType) -> [QueryService] {
        let typeIds = enabledServiceTypeIDs(windowType)
        var result: [QueryService] = []

        for typeId in typeIds {
            guard let service = serviceFactory.service(withTypeId: typeId) else {
                continue
            }
            updateServiceInfo(service, windowType: windowType)
            result.append(service)
        }
        return result
    }

    func enabledServiceTypeIDs(_ windowType: QueryWindowType) -> [String] {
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

    func setServiceEnabled(_ enabled: Bool, serviceTypeId: String, windowType: QueryWindowType) {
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
                enabledQuery: QueryUsageStore.shared.queryCount == 0,
                windowType: windowType
            )
        info.enabled = enabled
        setServiceInfo(info, windowType: windowType)
    }

    /// Returns whether `serviceType` is enabled in at least one query window's service list.
    func isServiceEnabledInAnyWindow(_ serviceType: ServiceType) -> Bool {
        let windows: [QueryWindowType] = [.mini, .fixed, .main]
        for windowType in windows {
            let matchingIDs = allServiceTypes(windowType).filter {
                ServiceIdentifier($0).serviceType == serviceType
            }
            for typeId in matchingIDs {
                let identifier = ServiceIdentifier(typeId)
                let info = serviceInfo(
                    withType: identifier.serviceType,
                    serviceId: identifier.uuid,
                    windowType: windowType
                )
                if info?.enabled == true {
                    return true
                }
            }
        }
        return false
    }

    /// Mirrors `enabled` across every query window where `serviceType` is currently listed.
    func setServiceEnabledAcrossWindows(_ enabled: Bool, serviceType: ServiceType) {
        let windows: [QueryWindowType] = [.mini, .fixed, .main]
        for windowType in windows {
            let matchingIDs = allServiceTypes(windowType).filter {
                ServiceIdentifier($0).serviceType == serviceType
            }
            for typeId in matchingIDs {
                setServiceEnabled(enabled, serviceTypeId: typeId, windowType: windowType)
            }
        }
    }

    /// Returns a service instance with persisted flags applied.
    /// - Parameters:
    ///   - serviceTypeId: Service type identifier, possibly containing a UUID suffix.
    ///   - windowType: Target window type.
    /// - Returns: Configured service instance, or `nil` for unrecognized types.
    func service(_ serviceTypeId: String, windowType: QueryWindowType) -> QueryService? {
        guard let service = serviceFactory.service(withTypeId: serviceTypeId) else {
            // Missing or uninstalled plugins are expected when restoring saved window layouts.
            if ServiceIdentifier(serviceTypeId).serviceType.isPlugin {
                logInfo("Plugin service is currently unavailable: \(serviceTypeId)")
            } else {
                assertionFailure("Unsupported service type: \(serviceTypeId)")
                logError("Unsupported service type: \(serviceTypeId)")
            }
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
        windowType: QueryWindowType
    )
        -> QueryServiceConfiguration? {
        guard let data = storedServiceInfoData(type: type, serviceId: serviceId, windowType: windowType) else {
            return nil
        }

        let info = (try? decoder.decode(QueryServiceConfiguration.self, from: data))
            ?? QueryServiceConfiguration.decodeLegacy(
                from: data, fallbackType: type, serviceId: serviceId, windowType: windowType
            )
        return info?.normalized(serviceId: serviceId, windowType: windowType)
    }

    /// Persists a service info record.
    /// - Parameters:
    ///   - serviceInfo: Service info to persist.
    ///   - windowType: Target window type.
    func setServiceInfo(_ serviceInfo: QueryServiceConfiguration, windowType: QueryWindowType) {
        let normalizedInfo = serviceInfo.normalized(serviceId: serviceInfo.uuid, windowType: windowType)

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
    func setService(_ service: QueryService, windowType: QueryWindowType) {
        let serviceInfo = QueryServiceConfiguration.serviceInfo(with: service)
        setServiceInfo(serviceInfo, windowType: windowType)
    }

    /// Updates query enablement for a service.
    /// - Parameters:
    ///   - enabledQuery: Whether the service is allowed to query.
    ///   - serviceType: Service type identifier.
    ///   - serviceId: Unique service identifier.
    ///   - windowType: Target window type.
    func setEnabledQuery(
        _ enabledQuery: Bool,
        serviceType: ServiceType,
        serviceId: String,
        windowType: QueryWindowType
    ) {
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

    // MARK: Private

    private let userDefaults: UserDefaults
    private let serviceFactory: QueryServiceFactory
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private let defaultServiceTypeIDs: [String] = [
        ServiceType.youdao.rawValue,
        ServiceType.deepL.rawValue,
        ServiceType.builtInAI.rawValue,
    ]

    /// Ensures all known services have stored defaults for each window type.
    private func setup() {
        refreshCustomOpenAINames()
        let allWindowTypes: [QueryWindowType] = [.mini, .fixed, .main]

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
                        enabledQuery: QueryUsageStore.shared.queryCount == 0,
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
    private func updateServiceInfo(_ service: QueryService, windowType: QueryWindowType) {
        let info = serviceInfo(withType: service.serviceType(), serviceId: service.uuid, windowType: windowType)
        service.restoreConfiguration(info, windowType: windowType)
    }

    /// Builds the UserDefaults key for a service instance.
    /// - Parameters:
    ///   - serviceType: Base service type.
    ///   - serviceId: Unique service identifier.
    ///   - windowType: Window scope.
    /// - Returns: Namespaced storage key.
    private func key(
        forServiceType serviceType: ServiceType,
        serviceId: String,
        windowType: QueryWindowType
    )
        -> String {
        let baseType = ServiceIdentifier(serviceType.rawValue).serviceType.rawValue
        if serviceId.isEmpty {
            return "\(Constants.serviceInfoStorageKey)-\(baseType)-\(windowType.rawValue)"
        }
        return "\(Constants.serviceInfoStorageKey)-\(baseType)-\(serviceId)-\(windowType.rawValue)"
    }

    /// Builds the UserDefaults key for persisted service order.
    /// - Parameter windowType: Window scope.
    /// - Returns: Namespaced storage key.
    private func serviceTypesKey(of windowType: QueryWindowType) -> String {
        "\(Constants.allServiceTypesKey)-\(windowType.rawValue)"
    }

    private func defaultEnabledOnAddition(for metadata: QueryServiceMetadata) -> Bool {
        metadata.apiKeyRequirement != .agentCLI && !metadata.serviceType.isPlugin
    }

    private func ensureServiceInfoForAddition(metadata: QueryServiceMetadata, windowType: QueryWindowType) {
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
        // CLI services start disabled until configured and enabled by the user.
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
    private func storedServiceInfoData(type: ServiceType, serviceId: String, windowType: QueryWindowType) -> Data? {
        let baseKey = key(forServiceType: type, serviceId: serviceId, windowType: windowType)
        return userDefaults.data(forKey: baseKey)
    }
}

// MARK: - Constants

private enum Constants {
    static let serviceInfoStorageKey = "kServiceInfoStorageKey"
    static let allServiceTypesKey = "kAllServiceTypesKey"
}
