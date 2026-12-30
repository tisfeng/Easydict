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

    init(windowType: QueryWindowType = .fixed) {
        self.windowType = windowType
        self.serviceItems = Self.loadServiceItems(windowType)
        self.availableServiceItems = Self.loadAvailableServiceItems(windowType)
    }

    // MARK: Internal

    @Published private(set) var serviceItems: [ServiceListItem]

    @Published private(set) var availableServiceItems: [ServiceListItem]

    @Published private(set) var selectedService: QueryService?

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
        types.append(.screenshotOverlay)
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
        serviceItems = Self.loadServiceItems(windowType)
        availableServiceItems = Self.loadAvailableServiceItems(windowType)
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
        let previousEnabledTypeIds = ServiceStore.shared.enabledServiceTypeIDs(windowType)
        var serviceItems = serviceItems
        serviceItems.move(fromOffsets: fromOffsets, toOffset: toOffset)

        var serviceTypes = serviceItems.map(\.id)
        if windowType == .screenshotOverlay {
            // Reorder only visible slots. Hidden instances may support translation again later.
            let visibleIDs = Set(serviceTypes)
            var orderedIDs = serviceTypes.makeIterator()
            serviceTypes = ServiceStore.shared.allServiceTypes(windowType).map { id in
                visibleIDs.contains(id) ? (orderedIDs.next() ?? id) : id
            }
        }
        ServiceStore.shared.setAllServiceTypes(serviceTypes, windowType: windowType)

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
            guard ServiceStore.shared.addServiceType(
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
        let enabledTypeIds = Set(ServiceStore.shared.enabledServiceTypeIDs(targetWindow))
        if addedTypeIds.contains(where: { enabledTypeIds.contains($0) }) {
            NotificationCenter.default.postServiceUpdateNotification(windowType: targetWindow)
        }
        reloadLLMSubscribersIfNeeded(for: addedItems)
        updateServices()
    }

    func removeSelectedServices() {
        let selectedItems = selectedServiceItems
        guard !selectedItems.isEmpty, selectedItems.count < serviceItems.count else { return }

        let previousEnabledTypeIds = ServiceStore.shared.enabledServiceTypeIDs(windowType)
        let selectedTypeIds = Set(selectedItems.map(\.id))
        let storedTypeIds = windowType == .screenshotOverlay
            ? ServiceStore.shared.allServiceTypes(windowType)
            : serviceItems.map(\.id)
        let remainingTypeIds = storedTypeIds.filter { !selectedTypeIds.contains($0) }
        ServiceStore.shared.setAllServiceTypes(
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
        let previousEnabledTypeIds = ServiceStore.shared.enabledServiceTypeIDs(windowType)
        if selectedService?.serviceTypeWithUniqueIdentifier() == item.id {
            selectedService?.enabled = enabled
            if let selectedService {
                ServiceStore.shared.setService(selectedService, windowType: windowType)
            }
        } else {
            ServiceStore.shared.setServiceEnabled(
                enabled,
                serviceTypeId: item.id,
                windowType: windowType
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

    private var selectedItem: ServiceTabSelection? = .windowConfiguration
    private var selectionUpdateGeneration = 0

    private var selectedServiceItems: [ServiceListItem] {
        serviceItems.filter {
            selectedItems.contains(.service($0.id))
        }
    }

    private static func loadServiceItems(_ windowType: QueryWindowType) -> [ServiceListItem] {
        serviceItems(from: ServiceStore.shared.allServiceTypes(windowType), windowType: windowType)
    }

    private static func loadAvailableServiceItems(_ windowType: QueryWindowType) -> [ServiceListItem] {
        serviceItems(
            from: ServiceStore.shared.availableServiceTypeIDs(windowType: windowType),
            windowType: windowType,
            forAddition: true
        )
    }

    private static func serviceItems(
        from serviceTypeIds: [String],
        windowType: QueryWindowType,
        forAddition: Bool = false
    )
        -> [ServiceListItem] {
        serviceTypeIds.compactMap { typeId in
            guard let metadata = QueryServiceFactory.shared.metadata(withTypeId: typeId) else {
                return nil
            }
            if windowType == .screenshotOverlay {
                guard let service = QueryServiceFactory.shared.service(withTypeId: typeId),
                      service.supportsOverlayTranslation else {
                    return nil
                }
            }
            let createsNewInstance = forAddition
                && metadata.allowsMultipleInstances
                && metadata.uuid.isEmpty
            let info = ServiceStore.shared.serviceInfo(
                withType: metadata.serviceType,
                serviceId: metadata.uuid,
                windowType: windowType
            )
            return ServiceListItem(
                id: typeId,
                type: metadata.serviceType,
                name: createsNewInstance
                    ? I18nHelper.localizedString("service.configuration.custom_openai.create")
                    : metadata.title,
                enabled: info?.enabled == true,
                requirement: metadata.apiKeyRequirement,
                isStream: metadata.isStream,
                createsNewInstance: createsNewInstance
            )
        }
    }

    private func updateSelectedService() {
        guard case let .service(serviceID) = selectedItem else {
            selectedService = nil
            return
        }
        guard serviceItems.contains(where: { $0.id == serviceID }) else {
            selectedService = nil
            return
        }
        selectedService = ServiceStore.shared.service(serviceID, windowType: windowType)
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
        let currentEnabledTypeIds = ServiceStore.shared.enabledServiceTypeIDs(windowType)
        guard currentEnabledTypeIds != previousEnabledTypeIds else { return }
        NotificationCenter.default.postServiceUpdateNotification(windowType: windowType)
    }

    private func reloadLLMSubscribersIfNeeded(for items: [ServiceListItem]) {
        // Stream configuration observers cover all window memberships, so any
        // window can add or remove a service that changes the observed union.
        guard items.contains(where: { $0.isStream }) else { return }
        StreamSubscriptions.shared.reload()
    }
}
