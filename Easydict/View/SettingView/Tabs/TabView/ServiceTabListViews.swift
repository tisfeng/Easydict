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
                ServiceIcon(type: item.type, iconSize: 18, containerSize: 22)
                if isHTTP, item.type == .customOpenAI {
                    CustomServiceInstanceName(id: item.id, name: name, shortID: shortID)
                } else {
                    Text(verbatim: name).lineLimit(1)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            ServiceRequirementBadge(requirement: item.requirement, isSelected: isSelected)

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
        self._name = .init(serivceConfigurationKey(.name, serviceType: .customOpenAI, id: uuid, defaultValue: ""))
        self.content = content
    }

    // MARK: Internal

    var body: some View {
        let currentName = name
        return content(currentName.isEmpty ? NSLocalizedString("custom_openai", comment: "") : currentName)
    }

    // MARK: Private

    @Default private var name: String
    private let content: (String) -> Content
}

extension ServiceIdentifier {
    fileprivate var shortID: String { uuid.isEmpty ? "" : "#" + uuid.suffix(8) }
}

// MARK: - CustomServiceInstanceName

private struct CustomServiceInstanceName: View {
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
    let addServices: @MainActor ([ServiceListItem]) async -> ()
    let removeAction: () -> ()

    var body: some View {
        HStack(spacing: 0) {
            ServiceListControlButton(
                symbol: .plus,
                label: "setting.service.add"
            ) {
                isShowingAddServiceSheet = true
            }

            Divider()
                .frame(height: 14)

            ServiceListControlButton(
                symbol: .minus,
                label: "setting.service.remove"
            ) {
                removeAction()
            }
            .disabled(!canRemove)
        }
        .frame(width: 112, height: 24)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .sheet(isPresented: $isShowingAddServiceSheet) {
            AddServiceSheet(availableServiceItems: availableItems(), addServices: addServices)
                .environment(\.locale, locale)
        }
    }

    // MARK: Private

    @Environment(\.locale) private var locale
    @State private var isShowingAddServiceSheet = false
}

// MARK: - ServiceListControlButton

private struct ServiceListControlButton: View {
    // MARK: Internal

    let symbol: SFSymbol
    let label: LocalizedStringKey
    let action: () -> ()

    var body: some View {
        Button(action: action) {
            Image(systemSymbol: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isEnabled ? Color(nsColor: .labelColor) : Color(nsColor: .disabledControlTextColor))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isHovered && isEnabled ? Color.primary.opacity(0.06) : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .onHover { hovering in
            isHovered = hovering
        }
    }

    // MARK: Private

    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
}

// MARK: - AddServiceSheet

private struct AddServiceSheet: View {
    // MARK: Internal

    let availableServiceItems: [ServiceListItem]
    let addServices: @MainActor ([ServiceListItem]) async -> ()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("setting.service.add")
                .font(.headline)

            Divider()

            if availableServiceItems.isEmpty {
                Text("setting.service.add.empty")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(requirementGroups) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: group.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)

                                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 8) {
                                    ForEach(group.items) { item in
                                        AddServiceTile(
                                            item: item,
                                            isSelected: selectedTypeIds.contains(item.id)
                                        ) {
                                            toggleSelection(item)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.trailing, 2)
                }
                .disabled(additionTask != nil)
            }

            Divider()

            HStack {
                Spacer()
                if additionTask != nil {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(Text("setting.service.add"))
                }
                Button("cancel") {
                    additionTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 76)

                Button("ok") {
                    addSelectedServices()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedServiceItems.isEmpty || additionTask != nil)
                .frame(width: 76)
            }
        }
        .padding(16)
        .frame(width: 780, height: 580)
        .onDisappear { additionTask?.cancel() }
    }

    // MARK: Private

    @State private var selectedTypeIds: Set<String> = []
    @State private var additionTask: Task<(), Never>?

    @Environment(\.dismiss) private var dismiss

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
    }

    private var selectedServiceItems: [ServiceListItem] {
        availableServiceItems.filter {
            selectedTypeIds.contains($0.id)
        }
    }

    private var requirementGroups: [ServiceGroup] {
        ServiceAPIKeyRequirement.addSheetOrder.compactMap { requirement in
            let items = availableServiceItems.filter {
                $0.requirement == requirement
            }
            guard !items.isEmpty else {
                return nil
            }
            return ServiceGroup(title: ServiceRequirementBadge.title(for: requirement), items: items)
        }
    }

    private func toggleSelection(_ item: ServiceListItem) {
        if !selectedTypeIds.insert(item.id).inserted {
            selectedTypeIds.remove(item.id)
        }
    }

    private func addSelectedServices() {
        guard additionTask == nil else { return }
        let items = selectedServiceItems
        additionTask = Task { @MainActor in
            await addServices(items)
            guard !Task.isCancelled else { return }
            additionTask = nil
            dismiss()
        }
    }
}

// MARK: - AddServiceTile

private struct AddServiceTile: View {
    // MARK: Internal

    let item: ServiceListItem
    let isSelected: Bool
    let addAction: () -> ()

    var body: some View {
        Button(action: addAction) {
            HStack(spacing: 6) {
                ServiceIcon(type: item.type, iconSize: 22, containerSize: 24)

                Group {
                    if item.type == .customOpenAI, item.id.contains("#") {
                        CustomServiceInstanceName(
                            id: item.id,
                            name: item.name,
                            shortID: ServiceIdentifier(item.id).shortID
                        )
                    } else {
                        Text(verbatim: item.name).lineLimit(1)
                    }
                }
                .font(.callout)

                Spacer(minLength: 4)

                if isSelected {
                    Image(systemSymbol: .checkmarkCircleFill)
                        .font(.system(size: 14))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(overlayColor)
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(borderColor, lineWidth: borderWidth)
        }
        .animation(.easeOut(duration: 0.12), value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }

    // MARK: Private

    @State private var isHovered = false

    private var overlayColor: Color {
        switch (isSelected, isHovered) {
        case (true, true):
            Color.accentColor.opacity(0.20)
        case (true, false):
            Color.accentColor.opacity(0.14)
        case (false, true):
            Color.primary.opacity(0.06)
        case (false, false):
            Color.clear
        }
    }

    private var borderColor: Color {
        switch (isSelected, isHovered) {
        case (true, true):
            Color.accentColor
        case (true, false):
            Color.accentColor.opacity(0.80)
        case (false, true):
            Color.primary.opacity(0.24)
        case (false, false):
            Color.primary.opacity(0.14)
        }
    }

    private var borderWidth: CGFloat {
        isSelected ? 1.5 : 1
    }
}

// MARK: - ServiceIcon

private struct ServiceIcon: View {
    let type: ServiceType
    let iconSize: CGFloat
    let containerSize: CGFloat

    var body: some View {
        Image(type.rawValue)
            .resizable()
            .scaledToFit()
            .frame(width: iconSize, height: iconSize)
            .frame(width: containerSize, height: containerSize)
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

// MARK: - ServiceGroup

private struct ServiceGroup: Identifiable {
    let title: String
    let items: [ServiceListItem]

    var id: String { title }
}

extension ServiceAPIKeyRequirement {
    fileprivate static let addSheetOrder: [ServiceAPIKeyRequirement] = [
        .builtIn,
        .none,
        .agentCLI,
        .userProvided,
    ]
}
