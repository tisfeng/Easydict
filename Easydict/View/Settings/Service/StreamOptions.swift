//
//  StreamOptions.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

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

        if let openAIService = service as? BaseOpenAIService,
           openAIService.supportsOpenAIReasoningEffort {
            StaticPickerCell(
                titleKey: "service.configuration.reasoning_effort.title",
                key: openAIService.openAIReasoningEffortKey,
                values: OpenAIReasoningEffort.allCases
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
