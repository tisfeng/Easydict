//
//  StreamOptions.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

// MARK: - TranslationOptions

struct TranslationOptions: View {
    let service: StreamService

    var body: some View {
        StringToggleCell(
            titleKey: "service.configuration.openai.translation.title",
            key: service.translationKey
        )
        StringToggleCell(
            titleKey: "service.configuration.openai.sentence.title",
            key: service.sentenceKey
        )
        StringToggleCell(
            titleKey: "service.configuration.openai.dictionary.title",
            key: service.dictionaryKey
        )
    }
}

// MARK: - StreamOptions

struct StreamOptions: View {
    let service: StreamService

    var body: some View {
        if service.supportsReasoningEffort {
            StaticPickerCell(
                titleKey: "service.configuration.reasoning_effort.title",
                key: service.reasoningEffortDefaultsKey,
                values: ReasoningEffort.allCases
            )
        }

        if !(service is AIToolService) {
            PromptSettings(service: service)
            TranslationOptions(service: service)
        }
        StaticPickerCell(
            titleKey: "service.configuration.openai.usage_status.title",
            key: service.serviceUsageStatusKey,
            values: ServiceUsageStatus.allCases
        )
        if !(service is CLIService) {
            ToggleCell(
                titleKey: "service.configuration.openai.hide_think_tag_content.title",
                key: service.thinkTagKey
            )
        }
        if service is CustomOpenAIService {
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
}

// MARK: - OpenAIAPITypePicker

/// Chooses the custom OpenAI wire format and rewrites a recognized endpoint suffix to match.
struct OpenAIAPITypePicker: View {
    // MARK: Lifecycle

    init(service: CustomOpenAIService) {
        _apiType = .init(service.apiTypeKey)
        _endpoint = .init(service.endpointKey)
    }

    // MARK: Internal

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("service.configuration.custom_openai.api_type.title", selection: $apiType) {
                ForEach(OpenAIAPIType.allCases, id: \.self) { apiType in
                    Text(apiType.title)
                }
            }
            .onChange(of: apiType) { _, newValue in
                adaptEndpoint(to: newValue)
            }

            Text("service.configuration.custom_openai.api_type.footnote")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Private

    @Default private var apiType: OpenAIAPIType
    @Default private var endpoint: String

    private func adaptEndpoint(to apiType: OpenAIAPIType) {
        guard let url = URL(string: endpoint.trim()), url.isValid else {
            return
        }
        let adaptedURL = OpenAIEndpointAdapter().requestURL(endpoint: url, apiType: apiType).absoluteString
        if adaptedURL != endpoint {
            endpoint = adaptedURL
        }
    }
}
