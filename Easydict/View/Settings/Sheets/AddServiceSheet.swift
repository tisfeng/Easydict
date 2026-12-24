//
//  AddServiceSheet.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI

// MARK: - AddServiceSheet

struct AddServiceSheet: View {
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
