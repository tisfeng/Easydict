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
            if service.usesFreeformReasoningEffort {
                InputCell(
                    textFieldTitleKey: "service.configuration.reasoning_effort.title",
                    key: service.reasoningEffortTextKey,
                    placeholder: I18nHelper.localizedString("service.configuration.reasoning_effort.placeholder")
                )
            } else {
                StaticPickerCell(
                    titleKey: "service.configuration.reasoning_effort.title",
                    key: service.reasoningEffortDefaultsKey,
                    values: ReasoningEffort.allCases
                )
            }
        }

        if service.supportsExtraBody {
            ExtraBodyEditor(key: service.extraBodyJSONKey)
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

// MARK: - ExtraBodyEditor

/// Extra request body JSON editor with an inline validity hint.
private struct ExtraBodyEditor: View {
    // MARK: Lifecycle

    init(key: Defaults.Key<String>) {
        self.key = key
        _json = .init(key)
    }

    // MARK: Internal

    let key: Defaults.Key<String>

    @Default var json: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextEditorCell(
                titleKey: "service.configuration.custom_openai.extra_body.title",
                storedValueKey: key,
                placeholder: "service.configuration.custom_openai.extra_body.placeholder",
                footnote: "service.configuration.custom_openai.extra_body.footnote",
                minHeight: 80
            )
            .background(WindowAccessor(window: $window))
            .focused($isEditing)
            .onChange(of: isEditing) { _, focused in
                guard focused, let editor = window?.firstResponder as? NSTextView, !editor.isFieldEditor else { return }
                // Smart punctuation can invalidate JSON or silently change a string value.
                editor.isAutomaticQuoteSubstitutionEnabled = false
                editor.isAutomaticDashSubstitutionEnabled = false
            }

            if !ExtraBody(json: json).isValid {
                Text("service.configuration.custom_openai.extra_body.invalid_json")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: Private

    @FocusState private var isEditing: Bool
    @State private var window: NSWindow?
}
