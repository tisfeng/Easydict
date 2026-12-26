//
//  PromptSettings.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

struct PromptSettings: View {
    // MARK: Lifecycle

    init(service: StreamService) {
        self.service = service
        _showCustomPromptTextEditor = .init(service.enableCustomPromptKey)
    }

    // MARK: Internal

    let service: StreamService

    var body: some View {
        ToggleCell(
            titleKey: "service.configuration.openai.enable_custom_prompt.title",
            key: service.enableCustomPromptKey,
            footnote: "service.configuration.openai.enable_custom_prompt.footnote"
        )

        if showCustomPromptTextEditor {
            VStack(spacing: 12) {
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

    // MARK: Private

    @Default private var showCustomPromptTextEditor: Bool
}
