//
//  ServiceTabViewModel.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Foundation

// MARK: - ServiceTabSelection

enum ServiceTabSelection: Hashable {
    case windowConfiguration
    case service(String)
}

// MARK: - ServiceTabViewModel

@MainActor
class ServiceTabViewModel: ObservableObject {
    // MARK: Lifecycle

    init(
        windowType: QueryWindowType = .fixed,
        serviceStore: ServiceStore = .shared,
        streamSubscriptions: StreamSubscriptions? = nil
    ) {
        self.windowType = windowType
        self.serviceStore = serviceStore
        self.streamSubscriptions = streamSubscriptions ?? .shared
        self.serviceItems = Self.loadServiceItems(windowType, serviceStore: serviceStore)
        self.availableServiceItems = Self.loadAvailableServiceItems(windowType, serviceStore: serviceStore)
    }

    // MARK: Internal

    @Published private(set) var serviceItems: [ServiceListItem]

    @Published private(set) var availableServiceItems: [ServiceListItem]

    @Published private(set) var selectedService: QueryService?

    @Published private(set) var selectedUnavailablePluginItem: ServiceListItem?

    @Published private(set) var windowType: QueryWindowType

    @Published private(set) var selectedItems: Set<ServiceTabSelection> = [
        .windowConfiguration,
    ]

    var canRemoveSelectedServices: Bool {
        let selectedCount = selectedServiceItems.count
        return selectedCount > 0 && selectedCount < serviceItems.count
    }

    /// Computes which window types should appear in the service settings sidebar.
    /// Fixed window is always available; mini appears when selected for mouse or shortcut
    /// translation; main appears only when the main window is enabled.
    static func visibleWindowTypes(
        hideMainWindow: Bool,
        mouseWindowType: QueryWindowType,
        shortcutWindowType: QueryWindowType
    )
        -> [QueryWindowType] {
        var types: [QueryWindowType] = [.fixed]
        if mouseWindowType == .mini || shortcutWindowType == .mini {
            types.append(.mini)
        }
        if !hideMainWindow {
            types.append(.main)
        }
        return types
    }

    /// Ensures `windowType` stays within `visibleTypes`, falling back to `.fixed` when hidden.
    func syncVisibleWindowTypes(_ visibleTypes: [QueryWindowType]) {
        guard !visibleTypes.contains(windowType) else { return }
        selectWindow(visibleTypes.first ?? .fixed)
    }

    func selectWindow(_ type: QueryWindowType) {
        guard windowType != type else { return }
        windowType = type
        refreshServiceNames()
        setSelection([.windowConfiguration])
    }

    func refreshServiceNames() {
        serviceItems = Self.loadServiceItems(windowType, serviceStore: serviceStore)
        availableServiceItems = Self.loadAvailableServiceItems(windowType, serviceStore: serviceStore)
    }

    func updateServices() {
        refreshServiceNames()

        let availableSelections = Set(
            serviceItems.map { ServiceTabSelection.service($0.id) }
        )
        let validSelections = selectedItems.filter {
            $0 == .windowConfiguration || availableSelections.contains($0)
        }
        setSelection(Set(validSelections), preferred: selectedItem)
    }

    func moveServices(fromOffsets: IndexSet, toOffset: Int) {
        let previousEnabledTypeIds = serviceStore.enabledServiceTypeIDs(windowType)
        var serviceItems = serviceItems
        serviceItems.move(fromOffsets: fromOffsets, toOffset: toOffset)

        let serviceTypes = serviceItems.map(\.id)
        serviceStore.setAllServiceTypes(serviceTypes, windowType: windowType)

        postServiceUpdateNotificationIfEnabledServicesChanged(
            from: previousEnabledTypeIds,
            windowType: windowType
        )
        updateServices()
    }

    func addServices(_ items: [ServiceListItem]) {
        let targetWindow = windowType
        var addedTypeIds: [String] = []
        var addedItems: [ServiceListItem] = []

        for item in items {
            let serviceTypeId = item.createsNewInstance
                ? "\(item.type.rawValue)#\(UUID().uuidString)"
                : item.id
            guard serviceStore.addServiceType(
                serviceTypeId,
                windowType: targetWindow
            ) else {
                continue
            }
            addedTypeIds.append(serviceTypeId)
            addedItems.append(item)
        }

        guard let selectedTypeId = addedTypeIds.last else { return }
        if windowType == targetWindow {
            setSelection([.service(selectedTypeId)])
        }
        let enabledTypeIds = Set(serviceStore.enabledServiceTypeIDs(targetWindow))
        if addedTypeIds.contains(where: { enabledTypeIds.contains($0) }) {
            NotificationCenter.default.postServiceUpdateNotification(windowType: targetWindow)
        }
        reloadLLMSubscribersIfNeeded(for: addedItems)
        updateServices()
    }

    func removeSelectedServices() {
        let selectedItems = selectedServiceItems
        guard !selectedItems.isEmpty, selectedItems.count < serviceItems.count else { return }

        let previousEnabledTypeIds = serviceStore.enabledServiceTypeIDs(windowType)
        let selectedTypeIds = Set(selectedItems.map(\.id))
        let remainingTypeIds = serviceItems
            .map(\.id)
            .filter { !selectedTypeIds.contains($0) }
        serviceStore.setAllServiceTypes(
            remainingTypeIds,
            windowType: windowType
        )

        setSelection([.windowConfiguration])
        postServiceUpdateNotificationIfEnabledServicesChanged(
            from: previousEnabledTypeIds,
            windowType: windowType
        )
        reloadLLMSubscribersIfNeeded(for: selectedItems)
        updateServices()
    }

    func selectItems(_ items: Set<ServiceTabSelection>) {
        let addedItems = items.subtracting(selectedItems)
        var selection = items

        if addedItems.contains(.windowConfiguration) {
            selection = [.windowConfiguration]
        } else {
            selection.remove(.windowConfiguration)
        }

        let preferredItem = orderedSelection(in: addedItems)
            ?? selectedItem
        setSelection(selection, preferred: preferredItem)
    }

    /// Defers selection changes until the current SwiftUI update has completed.
    func scheduleSelectionUpdate(_ items: Set<ServiceTabSelection>) {
        selectionUpdateGeneration += 1
        let generation = selectionUpdateGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, selectionUpdateGeneration == generation else { return }
            selectItems(items)
        }
    }

    func setServiceEnabled(_ enabled: Bool, for item: ServiceListItem) {
        guard !item.isPluginUnavailable else { return }
        let previousEnabledTypeIds = serviceStore.enabledServiceTypeIDs(windowType)
        if selectedService?.serviceTypeWithUniqueIdentifier() == item.id {
            selectedService?.enabled = enabled
            if let selectedService {
                serviceStore.setService(selectedService, windowType: windowType)
            }
        } else {
            serviceStore.setServiceEnabled(
                enabled,
                serviceTypeId: item.id,
                windowType: windowType
            )
        }

        if item.type.isPlugin {
            try? PluginManager.shared.syncEnabledState(
                forServiceType: item.type,
                enabledInWindow: enabled,
                serviceStore: serviceStore
            )
        }

        postServiceUpdateNotificationIfEnabledServicesChanged(
            from: previousEnabledTypeIds,
            windowType: windowType
        )
        reloadLLMSubscribersIfNeeded(for: [item])
        updateServices()
    }

    // MARK: Private

    private let serviceStore: ServiceStore
    private let streamSubscriptions: StreamSubscriptions
    private var selectedItem: ServiceTabSelection? = .windowConfiguration
    private var selectionUpdateGeneration = 0

    private var selectedServiceItems: [ServiceListItem] {
        serviceItems.filter {
            selectedItems.contains(.service($0.id))
        }
    }

    private static func loadServiceItems(
        _ windowType: QueryWindowType,
        serviceStore: ServiceStore
    )
        -> [ServiceListItem] {
        serviceItems(
            from: serviceStore.allServiceTypes(windowType),
            windowType: windowType,
            serviceStore: serviceStore
        )
    }

    private static func loadAvailableServiceItems(
        _ windowType: QueryWindowType,
        serviceStore: ServiceStore
    )
        -> [ServiceListItem] {
        serviceItems(
            from: serviceStore.availableServiceTypeIDs(windowType: windowType),
            windowType: windowType,
            forAddition: true,
            serviceStore: serviceStore
        )
    }

    private static func serviceItems(
        from serviceTypeIds: [String],
        windowType: QueryWindowType,
        forAddition: Bool = false,
        serviceStore: ServiceStore
    )
        -> [ServiceListItem] {
        serviceTypeIds.compactMap { typeId in
            guard let metadata = QueryServiceFactory.shared.metadata(withTypeId: typeId) else {
                // Keep unavailable/uninstalled plugin IDs in window lists as placeholders so
                // reordering or editing other services never silently drops their saved order.
                let identifier = ServiceIdentifier(typeId)
                guard !forAddition, identifier.serviceType.isPlugin else {
                    return nil
                }
                let fallbackName = identifier.serviceType.pluginID ?? typeId
                return ServiceListItem(
                    id: typeId,
                    type: identifier.serviceType,
                    name: fallbackName,
                    enabled: false,
                    requirement: .none,
                    isStream: false,
                    createsNewInstance: false,
                    isPlugin: true,
                    isPluginUnavailable: true
                )
            }
            let createsNewInstance = forAddition
                && metadata.allowsMultipleInstances
                && metadata.uuid.isEmpty
            let info = serviceStore.serviceInfo(
                withType: metadata.serviceType,
                serviceId: metadata.uuid,
                windowType: windowType
            )
            let isEnabled: Bool
            if let pluginID = metadata.serviceType.pluginID {
                isEnabled = (info?.enabled == true)
                    && (PluginManager.shared.plugin(id: pluginID)?.enabled == true)
            } else {
                isEnabled = info?.enabled == true
            }
            return ServiceListItem(
                id: typeId,
                type: metadata.serviceType,
                name: createsNewInstance
                    ? I18nHelper.localizedString("service.configuration.custom_openai.create")
                    : metadata.title,
                enabled: isEnabled,
                requirement: metadata.apiKeyRequirement,
                isStream: metadata.isStream,
                createsNewInstance: createsNewInstance,
                isPlugin: metadata.serviceType.isPlugin,
                isPluginUnavailable: false
            )
        }
    }

    private func updateSelectedService() {
        guard case let .service(serviceID) = selectedItem else {
            selectedService = nil
            selectedUnavailablePluginItem = nil
            return
        }
        guard let matchedItem = serviceItems.first(where: { $0.id == serviceID }) else {
            selectedService = nil
            selectedUnavailablePluginItem = nil
            return
        }
        if matchedItem.isPluginUnavailable {
            selectedService = nil
            selectedUnavailablePluginItem = matchedItem
            return
        }
        selectedUnavailablePluginItem = nil
        selectedService = serviceStore.service(serviceID, windowType: windowType)
    }

    private func orderedSelection(
        in selections: Set<ServiceTabSelection>
    )
        -> ServiceTabSelection? {
        if selections.contains(.windowConfiguration) {
            return .windowConfiguration
        }
        return serviceItems.reversed().lazy
            .map { ServiceTabSelection.service($0.id) }
            .first { selections.contains($0) }
    }

    private func setSelection(
        _ selection: Set<ServiceTabSelection>,
        preferred: ServiceTabSelection? = nil
    ) {
        selectionUpdateGeneration += 1
        let selection = selection.isEmpty
            ? Set([ServiceTabSelection.windowConfiguration])
            : selection
        selectedItems = selection
        selectedItem = preferred.flatMap {
            selection.contains($0) ? $0 : nil
        } ?? orderedSelection(in: selection)
        updateSelectedService()
    }

    private func postServiceUpdateNotificationIfEnabledServicesChanged(
        from previousEnabledTypeIds: [String],
        windowType: QueryWindowType
    ) {
        let currentEnabledTypeIds = serviceStore.enabledServiceTypeIDs(windowType)
        guard currentEnabledTypeIds != previousEnabledTypeIds else { return }
        NotificationCenter.default.postServiceUpdateNotification(windowType: windowType)
    }

    private func reloadLLMSubscribersIfNeeded(for items: [ServiceListItem]) {
        // Stream configuration observers cover all window memberships, so any
        // window can add or remove a service that changes the observed union.
        guard items.contains(where: { $0.isStream }) else { return }
        streamSubscriptions.reload()
    }
}
