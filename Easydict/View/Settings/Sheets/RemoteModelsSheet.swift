//
//  RemoteModelsSheet.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI

// MARK: - RemoteModelsSheet

struct RemoteModelsSheet: View {
    // MARK: Internal

    let titleKey: LocalizedStringKey
    let existingModels: [String]
    let modelLookupID: (String) -> String
    let modelGroupName: (String) -> String?
    let fetchModels: () async throws -> [String]
    let onSave: ([String], [String]) -> ()

    var body: some View {
        VStack(spacing: 12) {
            Text(titleKey)
                .font(.headline)

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !errorMessage.isEmpty {
                errorView
            } else {
                pickerView
            }

            HStack {
                Spacer()
                Button("common.cancel", role: .cancel) {
                    dismiss()
                }
                Button("common.ok") {
                    let remoteModelIDs = models.map(\.id)
                    let selectedModelIDs = remoteModelIDs.filter(selectedIDs.contains)
                    dismiss()
                    Task { @MainActor in
                        onSave(remoteModelIDs, selectedModelIDs)
                    }
                }
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .settingsSheetFrame(width: .standard, height: 440)
        .task {
            await loadModels()
        }
    }

    // MARK: Private

    @Environment(\.dismiss) private var dismiss
    @State private var models: [RemoteModelRow] = []
    @State private var selectedIDs = Set<String>()
    @State private var searchText = ""
    @State private var selectedGroup = ""
    @State private var isLoading = true
    @State private var errorMessage = ""

    private var filteredModels: [RemoteModelRow] {
        let query = searchText.trim()
        return models.filter { model in
            let matchesGroup = selectedGroup.isEmpty || model.groupName == selectedGroup
            let matchesSearch = query.isEmpty || model.id.localizedCaseInsensitiveContains(query)
            return matchesGroup && matchesSearch
        }
    }

    private var selectableIDs: [String] {
        filteredModels.map(\.id)
    }

    private var isAllSelected: Bool {
        !selectableIDs.isEmpty && selectableIDs.allSatisfy(selectedIDs.contains)
    }

    private var canSave: Bool {
        !isLoading && errorMessage.isEmpty && !models.isEmpty
    }

    private var modelGroups: [String] {
        var groups = Set<String>()
        return models.compactMap(\.groupName).filter {
            groups.insert($0).inserted
        }
    }

    private var pickerView: some View {
        VStack(spacing: 10) {
            TextField("service.configuration.fetch_models.search", text: $searchText)
                .textFieldStyle(.roundedBorder)

            HStack {
                if !modelGroups.isEmpty {
                    Picker(selection: $selectedGroup) {
                        Text(verbatim: "All").tag("")
                        ForEach(modelGroups, id: \.self) { groupName in
                            Text(groupName).tag(groupName)
                        }
                    } label: {
                        EmptyView()
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                Button {
                    toggleSelectAll()
                } label: {
                    Text(
                        isAllSelected
                            ? "service.configuration.fetch_models.deselect_all"
                            : "service.configuration.fetch_models.select_all"
                    )
                }
                .disabled(selectableIDs.isEmpty)
                Spacer()
            }

            List(filteredModels) { model in
                modelToggle(model)
            }
        }
    }

    private var errorView: some View {
        VStack(spacing: 12) {
            Text("error.api")
                .font(.headline)
            Text(errorMessage)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            Button("common.retry") {
                Task { await loadModels() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modelToggle(_ model: RemoteModelRow) -> some View {
        Toggle(isOn: binding(for: model.id)) {
            Text(model.id)
                .textSelection(.enabled)
        }
    }

    private func binding(for modelID: String) -> Binding<Bool> {
        Binding {
            selectedIDs.contains(modelID)
        } set: { isSelected in
            if isSelected {
                selectedIDs.insert(modelID)
            } else {
                selectedIDs.remove(modelID)
            }
        }
    }

    private func toggleSelectAll() {
        if isAllSelected {
            selectableIDs.forEach { selectedIDs.remove($0) }
        } else {
            selectedIDs.formUnion(selectableIDs)
        }
    }

    @MainActor
    private func loadModels() async {
        isLoading = true
        errorMessage = ""
        selectedIDs.removeAll()

        do {
            let existingModelSet = Set(existingModels.map(modelLookupID))
            models = try await fetchModels().map {
                RemoteModelRow(
                    id: $0,
                    exists: existingModelSet.contains(modelLookupID($0)),
                    groupName: modelGroupName($0)
                )
            }
            selectedIDs = Set(models.filter(\.exists).map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }
}

// MARK: - RemoteModelRow

private struct RemoteModelRow: Identifiable {
    let id: String
    let exists: Bool
    let groupName: String?
}
