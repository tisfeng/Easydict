//
//  ServiceTab.swift
//  Easydict
//
//  Created by phlpsong on 2024/1/6.
//  Copyright © 2024 izual. All rights reserved.
//

import Combine
import Defaults
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - ServiceTab

struct ServiceTab: View {
    // MARK: Internal

    @Binding var showHTTP: Bool

    var body: some View {
        // Isolate the scope picker's adaptive sizing from repeated list layout during scrolling.
        GeometryReader { _ in
            VStack(alignment: .leading, spacing: 0) {
                if visibleWindowTypes.count > 1 || server.listener != nil {
                    ServiceScopePicker(
                        scope: scope, windowTypes: visibleWindowTypes, hasHTTP: server.listener != nil
                    )
                    .padding(.horizontal, 40)
                    .padding(.top, 16)
                }

                serviceColumns
            }
        }
        .onReceive(serviceHasUpdatedNotification) { _ in
            viewModel.updateServices()
        }
        .onAppear {
            viewModel.syncVisibleWindowTypes(visibleWindowTypes)
        }
        .onChange(of: server.listener) { listener in
            if listener == nil { showHTTP = false }
        }
        .onChange(of: visibleWindowTypes) { newValue in
            viewModel.syncVisibleWindowTypes(newValue)
        }
    }

    // MARK: Private

    @ObservedObject private var server = VaporServer.shared
    @State private var httpService: QueryService?
    @StateObject private var viewModel: ServiceTabViewModel = .init()

    @Default(.hideMainWindow) private var hideMainWindow
    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType

    private let serviceHasUpdatedNotification = NotificationCenter.default
        .publisher(for: .serviceHasUpdated)
        .receive(on: DispatchQueue.main)

    private var httpAddress: String? { showHTTP ? server.listener?.address : nil }

    private var scope: Binding<ServiceScope> {
        Binding(
            get: { httpAddress == nil ? .window(viewModel.windowType) : .http },
            set: { value in
                // The segmented picker can write its binding during a SwiftUI update.
                DispatchQueue.main.async {
                    showHTTP = value == .http && server.listener != nil
                    if case let .window(type) = value { viewModel.selectWindow(type) }
                }
            }
        )
    }

    private var visibleWindowTypes: [QueryWindowType] {
        ServiceTabViewModel.visibleWindowTypes(
            hideMainWindow: hideMainWindow,
            mouseWindowType: mouseSelectTranslateWindowType,
            shortcutWindowType: shortcutSelectTranslateWindowType
        )
    }

    private var serviceColumns: some View {
        ZStack {
            ServicePaneHost(isActive: httpAddress == nil) {
                WindowServicePane()
                    .environmentObject(viewModel)
            }

            if let listener = server.listener {
                ServicePaneHost(isActive: showHTTP) {
                    HTTPServicePane(address: listener.address, selection: $httpService)
                }
                // Recreate the HTTP root only when its immutable listener address changes.
                .id(listener.address)
            }
        }
        .padding(.leading, 40)
        .padding(.trailing, 20)
    }
}

// MARK: - WindowServicePane

private struct WindowServicePane: View {
    // MARK: Internal

    var body: some View {
        ServiceColumns {
            windowList
        } detail: {
            if let service = viewModel.selectedService {
                ServiceDetailView(service: service)
            } else {
                WindowConfigurationView(windowType: viewModel.windowType)
            }
        }
    }

    // MARK: Private

    @EnvironmentObject private var viewModel: ServiceTabViewModel

    private var serviceSelection: Set<ServiceTabSelection> {
        viewModel.selectedItems.filter {
            if case .service = $0 { return true }
            return false
        }
    }

    private var windowList: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                WindowConfigurationRow(
                    isSelected: viewModel.selectedItems.contains(.windowConfiguration)
                ) {
                    viewModel.selectItems([.windowConfiguration])
                }

                Divider()

                List(
                    selection: Binding(
                        get: { serviceSelection },
                        set: { newSelection in
                            guard newSelection != serviceSelection else { return }
                            viewModel.scheduleSelectionUpdate(newSelection)
                        }
                    )
                ) {
                    ServiceItems()
                }
                .listStyle(.plain)
                .scrollIndicators(.never)
            }
            .borderedCard()

            ServiceListControls(
                canRemove: viewModel.canRemoveSelectedServices,
                availableItems: { viewModel.availableServiceItems },
                addServices: viewModel.addServices,
                removeAction: viewModel.removeSelectedServices
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - HTTPServicePane

private struct HTTPServicePane: View {
    let address: String

    @Binding var selection: QueryService?

    var body: some View {
        ServiceColumns {
            HTTPServiceList(selection: $selection)
        } detail: {
            if let selection {
                ServiceDetailView(service: selection, httpAddress: address)
            } else {
                HTTPAccessNotice()
            }
        }
    }
}

// MARK: - ServiceColumns

private struct ServiceColumns<Sidebar: View, Detail: View>: View {
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 12) { sidebar }
                .frame(width: 272)
                .frame(maxHeight: .infinity)
                .padding(.vertical, 20)

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - EnvironmentValues

extension EnvironmentValues {
    /// Only sensitive fields and validation tasks need to react to a hidden pane.
    @Entry var servicePaneDidHide: AnyPublisher<(), Never> = Empty().eraseToAnyPublisher()
}

// MARK: - ServicePaneHost

/// Keep each pane mounted in its own responder tree. Its model and bindings drive updates
/// independently, so changing scope never has to replace the root or disable every control.
private struct ServicePaneHost<Content: View>: View {
    // MARK: Internal

    let isActive: Bool
    @ViewBuilder let content: Content

    var body: some View {
        Pane(isActive: isActive) {
            content
                .environment(\.servicePaneDidHide, didHide.eraseToAnyPublisher())
                .interfaceLanguage()
        }
        .onChange(of: isActive) { active in
            if !active { didHide.send() }
        }
    }

    // MARK: Private

    private struct Pane<Root: View>: NSViewRepresentable {
        let isActive: Bool
        @ViewBuilder let root: Root

        func makeNSView(context: Context) -> NSView {
            // Keep the inner layout independent of the outer SwiftUI layout proposals.
            let container = NSView()
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            container.addSubview(host)
            container.isHidden = !isActive
            return container
        }

        func updateNSView(_ container: NSView, context: Context) {
            container.isHidden = !isActive
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }
    }

    @State private var didHide = PassthroughSubject<(), Never>()
}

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
        self.languageObserver = NotificationCenter.default.publisher(for: .languagePreferenceChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reloadServiceItems() }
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

    /// Computes which window types should appear in the service scope picker.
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

    /// Publish the new scope and its rows together, preserving selection when returning from HTTP.
    func selectWindow(_ type: QueryWindowType) {
        guard windowType != type else { return }
        windowType = type
        reloadServiceItems()
        setSelection([.windowConfiguration])
    }

    func updateServices() {
        reloadServiceItems()

        let availableSelections = Set(
            serviceItems.map { ServiceTabSelection.service($0.id) }
        )
        let validSelections = selectedItems.filter {
            $0 == .windowConfiguration || availableSelections.contains($0)
        }
        setSelection(Set(validSelections), preferred: selectedItem)
    }

    func moveServices(fromOffsets: IndexSet, toOffset: Int) {
        let previousEnabledTypeIds = LocalStorage.shared().enabledServiceTypeIDs(windowType)
        var serviceItems = serviceItems
        serviceItems.move(fromOffsets: fromOffsets, toOffset: toOffset)

        let serviceTypes = serviceItems.map(\.id)
        LocalStorage.shared().setAllServiceTypes(serviceTypes, windowType: windowType)

        postServiceUpdateNotificationIfEnabledServicesChanged(
            from: previousEnabledTypeIds,
            windowType: windowType
        )
        updateServices()
    }

    func addServices(_ items: [ServiceListItem]) async {
        let targetWindow = windowType
        var addedTypeIds: [String] = []
        var addedItems: [ServiceListItem] = []

        for item in items {
            guard !Task.isCancelled else { break }
            let serviceTypeId = item.createsNewInstance
                ? "\(item.type.rawValue)#\(UUID().uuidString)"
                : item.id
            guard await LocalStorage.shared().addServiceType(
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
        let enabledTypeIds = Set(LocalStorage.shared().enabledServiceTypeIDs(targetWindow))
        if addedTypeIds.contains(where: { enabledTypeIds.contains($0) }) {
            NotificationCenter.default.postServiceUpdateNotification(windowType: targetWindow)
        }
        reloadLLMSubscribersIfNeeded(for: addedItems)
        updateServices()
    }

    func removeSelectedServices() {
        let selectedItems = selectedServiceItems
        guard !selectedItems.isEmpty, selectedItems.count < serviceItems.count else { return }

        let previousEnabledTypeIds = LocalStorage.shared().enabledServiceTypeIDs(windowType)
        let selectedTypeIds = Set(selectedItems.map(\.id))
        let remainingTypeIds = serviceItems
            .map(\.id)
            .filter { !selectedTypeIds.contains($0) }
        LocalStorage.shared().setAllServiceTypes(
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
        let previousEnabledTypeIds = LocalStorage.shared().enabledServiceTypeIDs(windowType)
        if selectedService?.serviceTypeWithUniqueIdentifier() == item.id {
            selectedService?.enabled = enabled
            if let selectedService {
                LocalStorage.shared().setService(selectedService, windowType: windowType)
            }
        } else {
            LocalStorage.shared().setServiceEnabled(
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

    private var languageObserver: AnyCancellable?
    private var selectedItem: ServiceTabSelection? = .windowConfiguration
    private var selectionUpdateGeneration = 0

    private var selectedServiceItems: [ServiceListItem] {
        serviceItems.filter {
            selectedItems.contains(.service($0.id))
        }
    }

    private static func loadServiceItems(_ windowType: QueryWindowType) -> [ServiceListItem] {
        serviceItems(from: LocalStorage.shared().allServiceTypes(windowType), windowType: windowType)
    }

    private static func loadAvailableServiceItems(_ windowType: QueryWindowType) -> [ServiceListItem] {
        serviceItems(
            from: LocalStorage.shared().availableServiceTypeIDs(windowType: windowType),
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
            let createsNewInstance = forAddition
                && metadata.allowsMultipleInstances
                && metadata.uuid.isEmpty
            let info = LocalStorage.shared().serviceInfo(
                withType: metadata.serviceType,
                serviceId: metadata.uuid,
                windowType: windowType
            )
            return ServiceListItem(
                id: typeId,
                type: metadata.serviceType,
                name: createsNewInstance
                    ? NSLocalizedString("custom_openai", comment: "")
                    : metadata.title,
                enabled: info?.enabled == true,
                requirement: metadata.apiKeyRequirement,
                isStream: metadata.isStream,
                createsNewInstance: createsNewInstance
            )
        }
    }

    /// Refresh localized snapshots without replacing the selected service or its editor.
    private func reloadServiceItems() {
        serviceItems = Self.loadServiceItems(windowType)
        availableServiceItems = Self.loadAvailableServiceItems(windowType)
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
        selectedService = LocalStorage.shared().service(serviceID, windowType: windowType)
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
        let currentEnabledTypeIds = LocalStorage.shared().enabledServiceTypeIDs(windowType)
        guard currentEnabledTypeIds != previousEnabledTypeIds else { return }
        NotificationCenter.default.postServiceUpdateNotification(windowType: windowType)
    }

    private func reloadLLMSubscribersIfNeeded(for items: [ServiceListItem]) {
        // Stream configuration observers cover all window memberships, so any
        // window can add or remove a service that changes the observed union.
        guard items.contains(where: { $0.isStream }) else { return }
        GlobalContext.shared.reloadLLMServicesSubscribers()
    }
}

// MARK: - ServiceListItem

struct ServiceListItem: Identifiable {
    let id: String
    let type: ServiceType
    let name: String
    let enabled: Bool
    let requirement: ServiceAPIKeyRequirement
    let isStream: Bool
    let createsNewInstance: Bool
}

// MARK: - WindowConfigurationRow

private struct WindowConfigurationRow: View {
    // MARK: Internal

    let isSelected: Bool
    let action: () -> ()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemSymbol: .macwindow)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 22, height: 22)

                Text("setting.service.window_configuration")
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(6)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Private

    @State private var isHovering = false

    private var backgroundColor: Color {
        if isSelected {
            return Color.accentColor.opacity(0.14)
        }
        return isHovering ? Color.primary.opacity(0.05) : .clear
    }
}

// MARK: - ServiceDetailView

private struct ServiceDetailView: View {
    let service: QueryService
    var httpAddress: String?

    var body: some View {
        let configuration = service.configurationListItems() as? (any View)
        if configuration != nil || httpAddress != nil {
            Form {
                if let httpAddress {
                    HTTPRequestSection(service: service, address: httpAddress)
                }
                if let configuration {
                    AnyView(configuration)
                }
            }
            .formStyle(.grouped)
            .id(service.serviceTypeWithUniqueIdentifier())
        } else {
            Text("setting.service.detail.no_configuration \(service.name())")
        }
    }
}

// MARK: - ServiceScope

private enum ServiceScope: Hashable {
    case window(QueryWindowType)
    case http
}

// MARK: - ServiceScopePicker

private struct ServiceScopePicker: View {
    // MARK: Internal

    @Binding var scope: ServiceScope

    let windowTypes: [QueryWindowType]
    let hasHTTP: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            picker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
            picker.pickerStyle(.menu)
        }
    }

    // MARK: Private

    private var picker: some View {
        Picker(selection: $scope) {
            ForEach(windowTypes, id: \.rawValue) { windowType in
                Text(windowType.localizedStringResource)
                    .tag(ServiceScope.window(windowType))
            }
            if hasHTTP {
                Text(verbatim: "HTTP").tag(ServiceScope.http)
            }
        } label: {
            Text("service")
        }
        .labelsHidden()
    }
}
