//
//  StreamSettings.swift
//  Easydict
//
//  Created by tisfeng on 2024/6/20.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

// MARK: - StreamSettings

struct StreamSettings: View {
    // MARK: Internal

    enum Credentials {
        case apiKey, endpoint, both, none
    }

    let service: StreamService
    var credentials: Credentials = .both

    var body: some View {
        ServiceCredentialsSection(
            service: service,
            observeKeys: service.observeKeys
        ) {
            if service is CustomOpenAIService {
                InputCell(
                    textFieldTitleKey: "service.configuration.custom_openai.name.title",
                    key: service.nameKey,
                    placeholder: CustomOpenAIService.defaultName(for: service.uuid),
                    limitLength: 20
                )
            }

            if credentials == .both || credentials == .apiKey {
                SecureInputCell(
                    textFieldTitleKey: "service.configuration.openai.api_key.title",
                    key: service.apiKeyKey,
                    placeholder: service.apiKeyPlaceholder
                )
            }

            if hasEndpoint {
                SecureInputCell(
                    textFieldTitleKey: "service.configuration.openai.endpoint.title",
                    key: service.endpointKey,
                    placeholder: service.endpointPlaceholder,
                    isSecret: false
                )
            }

            if service.supportsAPITypePicker {
                StaticPickerCell(
                    titleKey: "service.configuration.openai.api_type.title",
                    key: service.openAIAPITypeKey,
                    values: OpenAIAPIType.allCases
                )

                TextEditorCell(
                    titleKey: "service.configuration.openai.custom_headers.title",
                    storedValueKey: service.customHeadersKey,
                    placeholder: "service.configuration.openai.custom_headers.placeholder",
                    footnote: "service.configuration.openai.custom_headers.footnote",
                    minHeight: 55,
                    maxHeight: 120
                )
            }

            if !(service is AIToolService) {
                ModelSettings(service: service, hasEndpoint: hasEndpoint)
            }
            PickerCell(
                titleKey: "service.configuration.openai.model.title",
                selectionKey: service.modelKey,
                valuesKey: service.validModelsKey
            )
            StreamOptions(service: service)
        }
    }

    // MARK: Private

    private var hasEndpoint: Bool { credentials == .both || credentials == .endpoint }
}
