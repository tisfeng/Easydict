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
}

// MARK: - ServiceItems

struct ServiceItems: View {
    // MARK: Internal

    var body: some View {
        ForEach(viewModel.serviceItems) { item in
            ServiceItemView(item: item, isSelected: viewModel.selectedItems.contains(.service(item.id)))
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

private struct ServiceItemView: View {
    // MARK: Internal

    let item: ServiceListItem
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 4) {
            HStack {
                ServiceIcon(type: item.type, iconSize: 18, containerSize: 22)
                Text(verbatim: item.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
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
                Toggle(item.name, isOn: .constant(item.enabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .allowsHitTesting(false)
            }
            .buttonStyle(.borderless)
            .frame(width: 40, alignment: .center)
        }
        .listRowSeparator(.hidden)
        .listRowInsets(.init())
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    // MARK: Private

    @EnvironmentObject private var viewModel: ServiceTabViewModel

    private func toggleEnabled() {
        viewModel.setServiceEnabled(!item.enabled, for: item)
    }
}

// MARK: - ServiceListControls

struct ServiceListControls: View {
    // MARK: Internal

    var body: some View {
        HStack(spacing: 0) {
            ServiceListControlButton(
                symbol: .plus,
                label: "setting.service.button.add"
            ) {
                isShowingAddServiceSheet = true
            }

            Divider()
                .frame(height: 18)

            ServiceListControlButton(
                symbol: .minus,
                label: "setting.service.button.remove"
            ) {
                viewModel.removeSelectedServices()
            }
            .disabled(!viewModel.canRemoveSelectedServices)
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
        .sheet(isPresented: $isShowingAddServiceSheet) {
            AddServiceSheet()
                .environmentObject(viewModel)
                .environment(\.locale, locale)
        }
    }

    // MARK: Private

    @State private var isShowingAddServiceSheet = false
    @Environment(\.locale) private var locale
    @EnvironmentObject private var viewModel: ServiceTabViewModel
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

// MARK: - AddServiceSheet

private struct AddServiceSheet: View {
    // MARK: Internal

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("setting.service.add")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .center)

            Divider()

            if viewModel.availableServiceItems.isEmpty {
                Text("setting.service.add.empty")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(requirementGroups) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(group.title)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)

                                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 10) {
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
                }
                Button("common.cancel") {
                    additionTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 76)

                Button("common.ok") {
                    addSelectedServices()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedServiceItems.isEmpty || additionTask != nil)
                .frame(width: 76)
            }
        }
        .padding(20)
        .frame(width: 720, height: 600)
        .onDisappear { additionTask?.cancel() }
    }

    // MARK: Private

    @State private var selectedTypeIds: Set<String> = []
    @State private var additionTask: Task<(), Never>?

    @Environment(\.dismiss) private var dismiss

    @EnvironmentObject private var viewModel: ServiceTabViewModel

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)
    }

    private var selectedServiceItems: [ServiceListItem] {
        viewModel.availableServiceItems.filter {
            selectedTypeIds.contains($0.id)
        }
    }

    private var requirementGroups: [ServiceGroup] {
        ServiceAPIKeyRequirement.addSheetOrder.compactMap { requirement in
            let items = viewModel.availableServiceItems.filter {
                $0.requirement == requirement
            }
            guard !items.isEmpty else {
                return nil
            }
            return ServiceGroup(id: requirement, items: items)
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
            await viewModel.addServices(items)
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
            HStack(spacing: 8) {
                if item.createsNewInstance {
                    Image(systemSymbol: .plusCircle)
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)
                } else {
                    ServiceIcon(type: item.type, iconSize: 22, containerSize: 24)
                }

                Text(verbatim: item.name)
                    .font(.callout)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if isSelected {
                    Image(systemSymbol: .checkmarkCircleFill)
                        .font(.system(size: 14))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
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
    let id: ServiceAPIKeyRequirement
    let items: [ServiceListItem]

    var title: LocalizedStringKey {
        switch id {
        case .builtIn: "setting.service.group.built_in"
        case .none: "setting.service.group.no_key"
        case .agentCLI: "setting.service.group.cli"
        case .userProvided: "setting.service.group.key"
        }
    }
}

extension ServiceAPIKeyRequirement {
    fileprivate static let addSheetOrder: [ServiceAPIKeyRequirement] = [
        .builtIn,
        .none,
        .agentCLI,
        .userProvided,
    ]
}
