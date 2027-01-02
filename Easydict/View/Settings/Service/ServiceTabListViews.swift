//
//  ServiceTabListViews.swift
//  Easydict
//
//  Created by MoonMao on 2026/5/27.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - ServiceListItem

struct ServiceListItem: Identifiable {
    let id: String
    let type: ServiceType
    let name: String
    let enabled: Bool
    let requirement: ServiceAPIKeyRequirement
    let isStream: Bool
    let createsNewInstance: Bool
    var isPlugin: Bool = false
    var isPluginUnavailable: Bool = false
}

// MARK: - ServiceItems

struct ServiceItems: View {
    // MARK: Internal

    var body: some View {
        ForEach(viewModel.serviceItems) { item in
            ServiceItemView(item: item, isSelected: viewModel.selectedItems.contains(.service(item.id))) {
                viewModel.setServiceEnabled(!item.enabled, for: item)
            }
            .tag(ServiceTabSelection.service(item.id))
        }
        .onMove { source, destination in
            viewModel.moveServices(fromOffsets: source, toOffset: destination)
        }
    }

    // MARK: Private

    @EnvironmentObject private var viewModel: ServiceTabViewModel
}

// MARK: - ServiceItemView

struct ServiceItemView: View {
    // MARK: Internal

    let item: ServiceListItem
    let isSelected: Bool
    var isHTTP = false
    let toggleEnabled: () -> ()

    var body: some View {
        if item.type == .customOpenAI {
            let identifier = ServiceIdentifier(item.id)
            CustomServiceName(uuid: identifier.uuid) { name in
                row(name: name, shortID: identifier.shortID)
            }
        } else {
            row(name: item.name, shortID: "")
        }
    }

    // MARK: Private

    private var toggleLabel: LocalizedStringKey {
        isHTTP ? "setting.http.allow" : "setting.service.window_only"
    }

    private func row(name: String, shortID: String) -> some View {
        let toggleName = shortID.isEmpty ? name : name + " " + shortID
        return HStack(spacing: 4) {
            HStack {
                ServiceIconView(type: item.type, iconSize: 18, containerSize: 22)
                    .opacity(item.isPluginUnavailable ? 0.5 : 1)
                if isHTTP, item.type == .customOpenAI {
                    CustomServiceInstanceName(id: item.id, name: name, shortID: shortID)
                } else {
                    Text(verbatim: name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(item.isPluginUnavailable ? .secondary : .primary)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            if item.isPluginUnavailable {
                PluginBadge(
                    titleKey: "plugin.unavailable.badge",
                    tint: .orange,
                    isSelected: isSelected
                )
            } else if item.isPlugin {
                PluginBadge(
                    titleKey: "plugin.service.badge",
                    tint: .secondary,
                    isSelected: isSelected
                )
            } else {
                ServiceRequirementBadge(requirement: item.requirement, isSelected: isSelected)
            }

            // Magnet can trigger a SwiftUI List(selection:) edge case where the
            // first click on an unselected row selects the row before Toggle sees it.
            // The Button handles clicks while Toggle only renders the switch.
            Button {
                toggleEnabled()
            } label: {
                Toggle(toggleName, isOn: .constant(item.enabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .allowsHitTesting(false)
            }
            .buttonStyle(.borderless)
            .disabled(item.isPluginUnavailable)
            .frame(width: 40, alignment: .center)
            .help(toggleLabel)
            .accessibilityLabel(Text(toggleLabel) + Text(verbatim: " " + toggleName))
            .accessibilityValue(Text(item.enabled ? "setting.sheet.enabled" : "setting.sheet.disabled"))
        }
        .listRowSeparator(.hidden)
        .listRowInsets(.init())
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}

// MARK: - CustomServiceName

/// Observe just this instance, including HTTP-only services with no window subscribers.
struct CustomServiceName<Content: View>: View {
    // MARK: Lifecycle

    init(uuid: String, @ViewBuilder content: @escaping (String) -> Content) {
        self.uuid = uuid
        self._name = .init(serviceConfigurationKey(.name, serviceType: .customOpenAI, id: uuid, defaultValue: ""))
        self.content = content
    }

    // MARK: Internal

    var body: some View {
        _ = numbers[uuid] // Refresh when a window renumbers unnamed instances.
        return content(name.isEmpty ? CustomOpenAIService.defaultName(for: uuid) : name)
    }

    // MARK: Private

    private let uuid: String
    @Default private var name: String
    @Default(.customOpenAINameNumbers) private var numbers
    private let content: (String) -> Content
}

extension ServiceIdentifier {
    var shortID: String { uuid.isEmpty ? "" : "#" + uuid.suffix(8) }
}

// MARK: - CustomServiceInstanceName

struct CustomServiceInstanceName: View {
    let id: String
    let name: String
    let shortID: String

    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: name).lineLimit(1)
            if !shortID.isEmpty {
                Text(verbatim: shortID)
                    .font(.caption.monospaced())
                    .fixedSize()
            }
        }
        .help(id)
    }
}

// MARK: - ServiceListControls

struct ServiceListControls: View {
    // MARK: Internal

    let canRemove: Bool
    let availableItems: () -> [ServiceListItem]
    let addServices: @MainActor ([ServiceListItem]) -> ()
    let removeAction: () -> ()

    var body: some View {
        HStack(spacing: 0) {
            ServiceListControlButton(
                symbol: .plus,
                label: "setting.service.button.add"
            ) {
                activeSheet = .addService
            }

            Divider()
                .frame(height: 18)

            ServiceListControlButton(
                symbol: .minus,
                label: "setting.service.button.remove"
            ) {
                removeAction()
            }
            .disabled(!canRemove)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background(
            Color.primary.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addService:
                AddServiceSheet(
                    availableServiceItems: availableItems(),
                    addServices: addServices,
                    onInstallPlugin: {
                        activeSheet = nil
                        DispatchQueue.main.async {
                            if let url = PluginFilePicker.pickPackageOrFolder() {
                                activeSheet = .installPlugin(url)
                            }
                        }
                    },
                    onManagePlugins: {
                        activeSheet = nil
                        DispatchQueue.main.async {
                            activeSheet = .managePlugins
                        }
                    }
                )
                .environment(\.locale, locale)
            case .managePlugins:
                PluginManagerView()
                    .environment(\.locale, locale)
            case let .installPlugin(url):
                PluginInstallView(sourceURL: url)
                    .environment(\.locale, locale)
            }
        }
    }

    // MARK: Private

    private enum ActiveSheet: Identifiable {
        case addService
        case managePlugins
        case installPlugin(URL)

        // MARK: Internal

        var id: String {
            switch self {
            case .addService:
                "addService"
            case .managePlugins:
                "managePlugins"
            case let .installPlugin(url):
                "installPlugin:\(url.path)"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @Environment(\.locale) private var locale
}

// MARK: - ServiceListControlButton

private struct ServiceListControlButton: View {
    // MARK: Internal

    let symbol: SFSymbol
    let label: LocalizedStringKey
    let action: () -> ()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemSymbol: symbol)
                Text(label)
            }
            .font(.body.weight(.medium))
            .foregroundStyle(foregroundColor)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(isHovered && isEnabled ? Color.primary.opacity(0.06) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(symbol == .plus ? Text("setting.service.add") : Text("setting.service.remove"))
        .onHover { hovering in
            isHovered = hovering
        }
    }

    // MARK: Private

    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    private var foregroundColor: Color {
        guard isEnabled else { return .secondary }
        return symbol == .plus ? .accentColor : .primary
    }
}

// MARK: - ServiceIconView

struct ServiceIconView: View {
    // MARK: Lifecycle

    init(icon: ServiceIcon, iconSize: CGFloat, containerSize: CGFloat) {
        self.icon = icon
        self.iconSize = iconSize
        self.containerSize = containerSize
    }

    init(type: ServiceType, iconSize: CGFloat, containerSize: CGFloat) {
        if let pluginID = type.pluginID {
            self.icon = PluginManager.shared.serviceIcon(for: pluginID)
        } else {
            self.icon = .asset(type.rawValue)
        }
        self.iconSize = iconSize
        self.containerSize = containerSize
    }

    // MARK: Internal

    let icon: ServiceIcon
    let iconSize: CGFloat
    let containerSize: CGFloat

    var body: some View {
        iconContent
            .frame(width: iconSize, height: iconSize)
            .frame(width: containerSize, height: containerSize)
    }

    // MARK: Private

    @ViewBuilder
    private var iconContent: some View {
        switch icon {
        case let .asset(name):
            Image(name)
                .resizable()
                .scaledToFit()
        case let .plugin(url):
            let pixelSize = max(16, Int(ceil(iconSize * 2)))
            Image(nsImage: ServiceIcon.plugin(url).resolveNSImage(maxPixelSize: pixelSize))
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        case let .system(symbolName):
            Image(systemSymbol: SFSymbol(rawValue: symbolName))
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - ServiceRequirementBadge

private struct ServiceRequirementBadge: View {
    // MARK: Internal

    let requirement: ServiceAPIKeyRequirement
    let isSelected: Bool

    var body: some View {
        Text(verbatim: Self.title(for: requirement))
            .font(.caption2.weight(.medium))
            .foregroundStyle(foregroundColor)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(backgroundColor)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(borderColor, lineWidth: 0.5)
            }
    }

    static func title(for requirement: ServiceAPIKeyRequirement) -> String {
        switch requirement {
        case .none:
            "no-key"
        case .builtIn:
            "built-in"
        case .userProvided:
            "key"
        case .agentCLI:
            "cli"
        }
    }

    // MARK: Private

    private var foregroundColor: Color {
        if isSelected { return .white }
        return switch requirement {
        case .none:
            .secondary
        case .builtIn:
            .green
        case .userProvided:
            .orange
        case .agentCLI:
            .blue
        }
    }

    private var backgroundColor: Color {
        foregroundColor.opacity(0.12)
    }

    private var borderColor: Color {
        foregroundColor.opacity(0.28)
    }
}
