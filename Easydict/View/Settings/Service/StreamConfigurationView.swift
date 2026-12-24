//
//  StreamConfigurationView.swift
//  Easydict
//
//  Created by tisfeng on 2024/6/20.
//  Copyright © 2024 izual. All rights reserved.
//

import Combine
import Defaults
import Foundation
import SwiftUI

// MARK: - StreamConfigurationView

struct StreamConfigurationView: View {
    // MARK: Lifecycle

    init(
        service: StreamService,
        showCustomNameSection: Bool = false,
        showAPIKeySection: Bool = true,
        showEndpointSection: Bool = true,
        showSupportedModelsSection: Bool = true,
        showUsedModelSection: Bool = true,
        showCustomPromptSection: Bool = true,
        showTranslationToggle: Bool = true,
        showSentenceToggle: Bool = true,
        showDictionaryToggle: Bool = true,
        showUsageStatusPicker: Bool = true,
        showThinkTagContent: Bool = true,
        showStreamingToggle: Bool = false
    ) {
        self.service = service

        self.showCustomNameSection = showCustomNameSection
        self.showAPIKeySection = showAPIKeySection
        self.showEndpointSection = showEndpointSection
        self.showSupportedModelsSection = showSupportedModelsSection
        self.showUsedModelSection = showUsedModelSection
        self.showCustomPromptSection = showCustomPromptSection
        self.showTranslationToggle = showTranslationToggle
        self.showSentenceToggle = showSentenceToggle
        self.showDictionaryToggle = showDictionaryToggle
        self.showUsageStatusPicker = showUsageStatusPicker
        self.showThinkTagSection = showThinkTagContent
        self.showStreamingToggle = showStreamingToggle

        // Disable user to edit built-in supported models.
        self.isEditable = service.serviceType() != .builtInAI

        self._apiKey = .init(service.apiKeyKey)
        self._endpoint = .init(service.endpointKey)
        self._showCustomPromptTextEditor = .init(service.enableCustomPromptKey)
    }

    // MARK: Internal

    let service: StreamService

    let showCustomNameSection: Bool
    let showAPIKeySection: Bool
    let showEndpointSection: Bool
    let showSupportedModelsSection: Bool
    let showUsedModelSection: Bool
    let showCustomPromptSection: Bool
    let showTranslationToggle: Bool
    let showSentenceToggle: Bool
    let showDictionaryToggle: Bool
    let showUsageStatusPicker: Bool
    let showThinkTagSection: Bool
    let showStreamingToggle: Bool

    var isEditable = true

    @Default var apiKey: String
    @Default var endpoint: String

    // show system prompt and user prompt, according to service.enableCustomPrompt
    @Default var showCustomPromptTextEditor: Bool

    var body: some View {
        ServiceCredentialsSection(
            service: service,
            observeKeys: service.observeKeys
        ) {
            if showCustomNameSection {
                InputCell(
                    textFieldTitleKey: "service.configuration.custom_openai.name.title",
                    key: service.nameKey,
                    placeholder: CustomOpenAIService.defaultName(for: service.uuid),
                    limitLength: 20
                )
            }

            if showAPIKeySection {
                SecureInputCell(
                    textFieldTitleKey: "service.configuration.openai.api_key.title",
                    key: service.apiKeyKey,
                    placeholder: service.apiKeyPlaceholder
                )
            }

            if showEndpointSection {
                SecureInputCell(
                    textFieldTitleKey: "service.configuration.openai.endpoint.title",
                    key: service.endpointKey,
                    placeholder: service.endpointPlaceholder,
                    showText: true
                )
            }

            if showSupportedModelsSection {
                VStack(alignment: .trailing, spacing: 8) {
                    TextEditorCell(
                        titleKey: "service.configuration.custom_openai.supported_models.title",
                        storedValueKey: service.supportedModelsKey,
                        placeholder: "service.configuration.custom_openai.model.placeholder",
                        minHeight: 55,
                        maxHeight: 100
                    )
                    .disabled(!isEditable)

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
            }

            if showUsedModelSection {
                PickerCell(
                    titleKey: "service.configuration.openai.model.title",
                    selectionKey: service.modelKey,
                    valuesKey: service.validModelsKey
                )
            }

            if service.supportsReasoningEffort {
                StaticPickerCell(
                    titleKey: "service.configuration.reasoning_effort.title",
                    key: service.reasoningEffortDefaultsKey,
                    values: ReasoningEffort.allCases
                )
            }

            if showCustomPromptSection {
                ToggleCell(
                    titleKey: "service.configuration.openai.enable_custom_prompt.title",
                    key: service.enableCustomPromptKey,
                    footnote: "service.configuration.openai.enable_custom_prompt.footnote"
                )

                if showCustomPromptTextEditor {
                    VStack(spacing: 5) {
                        // system prompt
                        TextEditorCell(
                            titleKey: "service.configuration.openai.system_prompt.title",
                            storedValueKey: service.systemPromptKey,
                            placeholder: "service.configuration.openai.system_prompt.placeholder",
                            height: 100
                        )

                        // user prompt
                        TextEditorCell(
                            titleKey: "service.configuration.openai.user_prompt.title",
                            storedValueKey: service.userPromptKey,
                            placeholder: "service.configuration.openai.user_prompt.placeholder",
                            footnote: "service.configuration.openai.user_prompt.footnote",
                            height: 120
                        )
                    }
                }
            }

            if showTranslationToggle {
                StringToggleCell(
                    titleKey: "service.configuration.openai.translation.title",
                    key: service.translationKey
                )
            }
            if showSentenceToggle {
                StringToggleCell(
                    titleKey: "service.configuration.openai.sentence.title",
                    key: service.sentenceKey
                )
            }
            if showDictionaryToggle {
                StringToggleCell(
                    titleKey: "service.configuration.openai.dictionary.title",
                    key: service.dictionaryKey
                )
            }

            if showUsageStatusPicker {
                StaticPickerCell(
                    titleKey: "service.configuration.openai.usage_status.title",
                    key: service.serviceUsageStatusKey,
                    values: ServiceUsageStatus.allCases
                )
            }

            if showThinkTagSection {
                ToggleCell(
                    titleKey: "service.configuration.openai.hide_think_tag_content.title",
                    key: service.thinkTagKey
                )
            }

            if showStreamingToggle {
                ToggleCell(
                    titleKey: "service.configuration.custom_openai.enable_streaming.title",
                    key: service.enableStreamingKey,
                    footnote: "service.configuration.custom_openai.enable_streaming.footnote"
                )
            }

            if !service.uuid.isEmpty {
                LabeledContent {
                    Text(verbatim: service.serviceTypeWithUniqueIdentifier())
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                } label: {
                    Text("service.configuration.service_identifier.title")
                }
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
        showEndpointSection && service.remoteModelFetchRequiresEndpoint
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
