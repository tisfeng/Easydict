//
//  ModelSettings.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

struct ModelSettings: View {
    // MARK: Lifecycle

    init(service: StreamService, hasEndpoint: Bool) {
        self.service = service
        self.hasEndpoint = hasEndpoint
        _apiKey = .init(service.apiKeyKey)
        _endpoint = .init(service.endpointKey)
    }

    // MARK: Internal

    let service: StreamService
    let hasEndpoint: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextEditorCell(
                titleKey: "service.configuration.custom_openai.supported_models.title",
                storedValueKey: service.supportedModelsKey,
                placeholder: "service.configuration.custom_openai.model.placeholder",
                minHeight: 55,
                maxHeight: 100
            )
            .disabled(!isEditable)
            .onReceive(Defaults.publisher(service.supportedModelsKey, options: []).removeDuplicates()) { change in
                // Window services already observe this preference via StreamSubscriptions.
                let id = service.serviceTypeWithUniqueIdentifier()
                guard !ServiceStore.shared.serviceIDsAcrossWindows().contains(id) else { return }
                service.supportedModelsTextDidChanged(change.newValue)
            }

            if canFetchModels {
                Button {
                    isFetchModelsPresented = true
                } label: {
                    Text(fetchModelsTitle)
                }
                .disabled(isFetchModelsDisabled)
                .help(Text(fetchModelsHelp))
                .padding(.trailing, 10)
            }
        }
        .sheet(isPresented: $isFetchModelsPresented) {
            if service.canFetchRemoteModels {
                RemoteModelsSheet(
                    titleKey: fetchModelsTitle,
                    existingModels: existingModelIDs,
                    modelLookupID: { service.remoteModelLookupID($0) },
                    modelGroupName: { service.remoteModelGroupName($0) },
                    fetchModels: {
                        try await service.fetchRemoteModelIDs()
                    },
                    onSave: updateModels
                )
            }
        }
    }

    // MARK: Private

    @State private var isFetchModelsPresented = false

    @Default private var apiKey: String
    @Default private var endpoint: String

    private var isEditable: Bool { service.serviceType() != .builtInAI }

    private var canFetchModels: Bool {
        isEditable && service.canFetchRemoteModels
    }

    private var isFetchModelsDisabled: Bool {
        guard service.canFetchRemoteModels else { return true }
        if !isEditable { return true }
        if service.apiKeyRequirement().needsUserProvidedKey, apiKey.trim().isEmpty {
            return true
        }
        return shouldValidateFetchEndpoint && !isValidEndpoint(service.endpoint)
    }

    private var fetchModelsHelp: LocalizedStringKey {
        guard service.canFetchRemoteModels else {
            return "service.configuration.fetch_models.title"
        }
        if service.apiKeyRequirement().needsUserProvidedKey, apiKey.trim().isEmpty {
            return "error.missing_secret_key"
        }
        if shouldValidateFetchEndpoint, !isValidEndpoint(service.endpoint) {
            return "error.parameter"
        }
        return fetchModelsTitle
    }

    private var shouldValidateFetchEndpoint: Bool {
        hasEndpoint && service.remoteModelFetchRequiresEndpoint
    }

    private var fetchModelsTitle: LocalizedStringKey {
        service.serviceType() == .ollama
            ? "service.configuration.fetch_models.local_title"
            : "service.configuration.fetch_models.title"
    }

    private var existingModelIDs: [String] {
        let storedModels = Defaults[service.supportedModelsKey]
        return service.validModels(from: storedModels)
    }

    private func updateModels(remoteModelIDs: [String], selectedModelIDs: [String]) {
        guard !remoteModelIDs.isEmpty else { return }

        var models = service.validModels(from: Defaults[service.supportedModelsKey])
        let remoteModels = Set(remoteModelIDs.map { service.remoteModelLookupID($0) })
        let selectedModels = Set(selectedModelIDs.map { service.remoteModelLookupID($0) })

        models = models.filter {
            let modelID = service.remoteModelLookupID($0)
            return !remoteModels.contains(modelID) || selectedModels.contains(modelID)
        }

        var existingModels = Set<String>()
        models = models.filter {
            existingModels.insert(service.remoteModelLookupID($0)).inserted
        }
        for modelID in selectedModelIDs where existingModels.insert(service.remoteModelLookupID(modelID)).inserted {
            models.append(modelID)
        }
        service.supportedModels = service.supportedModels(from: models)
    }

    private func isValidEndpoint(_ endpoint: String) -> Bool {
        URL(string: endpoint.trim())?.isValid == true
    }
}
