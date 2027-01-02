//
//  SelectionTab.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/15.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

// MARK: - SelectionTab

/// Primary settings tab for mouse/shortcut text selection, window routing, and exclusion rules.
struct SelectionTab: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle("setting.advance.auto_show_query_icon", isOn: $autoShowQueryIcon)
                Toggle("setting.selection.auto_query_selected_text", isOn: $autoQuerySelectedText)
                Toggle("setting.advance.click_icon_query_info", isOn: $clickQuery)

                if autoShowQueryIcon {
                    SheetChevronRow("setting.selection.icon_conditions") {
                        IconTriggerConditionSheet()
                    }
                }
            } header: {
                Text("setting.advance.mouse_select_query.header")
            }

            Section {
                Picker(
                    "setting.advance.window.mouse_select_translate_window_type",
                    selection: $mouseSelectTranslateWindowType
                ) {
                    ForEach(QueryWindowType.availableOptions, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    "setting.advance.window.shortcut_select_translate_window_type",
                    selection: $shortcutSelectTranslateWindowType
                ) {
                    ForEach(QueryWindowType.availableOptions, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }
            } header: {
                Text("setting.selection.window.header")
            }

            Section {
                SheetChevronRow("setting.translation.sheet.selection_and_replacement") {
                    SelectionAndReplacementSheet()
                }

                SheetChevronRow(
                    "setting.selection.disabled_apps",
                    width: .compact,
                    height: 460
                ) {
                    DisabledAppSettingsSheet()
                }
            } header: {
                Text("setting.advanced")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.autoShowQueryIcon) private var autoShowQueryIcon
    @Default(.autoQuerySelectedText) private var autoQuerySelectedText
    @Default(.clickQuery) private var clickQuery
    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType
}

// MARK: - IconTriggerConditionSheet

/// Settings for excluded languages and minimum character length when showing the lookup icon.
private struct IconTriggerConditionSheet: View {
    // MARK: Internal

    var body: some View {
        let minLengthBinding = Binding<Double>(
            get: {
                Double(min(50, max(0, autoShowQueryIconMinTextLength)))
            },
            set: { newValue in
                autoShowQueryIconMinTextLength = min(50, max(0, Int(newValue)))
            }
        )

        Form {
            Section {
                LabeledContent("setting.advance.auto_show_query_icon.condition.language") {
                    ExcludedLanguagesMenu()
                }

                LabeledContent("setting.advance.auto_show_query_icon.condition.min_length") {
                    HStack(spacing: 8) {
                        Slider(value: minLengthBinding, in: 0 ... 50, step: 10)
                        Text(verbatim: "\(autoShowQueryIconMinTextLength)")
                            .frame(width: 32, alignment: .trailing)
                            .monospacedDigit()
                    }
                }
            } footer: {
                Text("setting.advance.auto_show_query_icon.condition.description")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.autoShowQueryIconMinTextLength) private var autoShowQueryIconMinTextLength
}

// MARK: - ExcludedLanguagesMenu

private struct ExcludedLanguagesMenu: View {
    // MARK: Internal

    var body: some View {
        Menu {
            Button("setting.advance.auto_show_query_icon.condition.language.none") {
                excludedLanguages.removeAll()
            }
            .disabled(excludedLanguages.isEmpty)
            Divider()
            languageOptions
        } label: {
            Text(verbatim: summary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: Private

    @Environment(\.locale) private var locale

    @Default(.autoShowQueryIconExcludedLanguages) private var excludedLanguages

    private var summary: String {
        guard !excludedLanguages.isEmpty else {
            return I18nHelper.localizedString("setting.advance.auto_show_query_icon.condition.language.none")
        }
        return excludedLanguages
            .sorted { $0.rawValue < $1.rawValue }
            .map { "\($0.flagEmoji) \($0.localizedName(in: locale))" }
            .joined(separator: ", ")
    }

    private var languageOptions: some View {
        ForEach(TranslationLanguage.allAvailableOptions, id: \.rawValue) { language in
            Toggle(isOn: Binding(
                get: { excludedLanguages.contains(language) },
                set: { isExcluded in
                    if isExcluded {
                        excludedLanguages.insert(language)
                    } else {
                        excludedLanguages.remove(language)
                    }
                }
            )) {
                Text(verbatim: "\(language.flagEmoji) \(language.localizedName(in: locale))")
            }
        }
    }
}

// MARK: - SelectionAndReplacementSheet

/// Advanced text selection, copy, and replacement compatibility settings.
private struct SelectionAndReplacementSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enableForceGetSelectedText) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_force_get_selected_text",
                        subtitleKey: "setting.advance.enable_force_get_selected_text.description"
                    )
                }

                Picker(
                    "setting.advance.force_get_selected_text_type",
                    selection: $forceGetSelectedTextType
                ) {
                    ForEach(ForceGetSelectedTextType.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Toggle(isOn: $preferAppleScriptAPI) {
                    SettingRowLabel(
                        titleKey: "setting.advance.prefer_applescript_api",
                        subtitleKey: "setting.advance.prefer_applescript_api.description"
                    )
                }

                Toggle(isOn: $enableCompatibilityReplace) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_compatibility_replace",
                        subtitleKey: "setting.advance.enable_compatibility_replace.description"
                    )
                }

                Picker(
                    "setting.advance.translate_and_replace.service",
                    selection: $translateAndReplaceServiceID
                ) {
                    ForEach(translateAndReplaceServiceIDs, id: \.self) { identifier in
                        if let metadata = QueryServiceFactory.shared.metadata(withTypeId: identifier) {
                            Text(metadata.title).tag(identifier)
                        }
                    }
                    if !translateAndReplaceServiceIDs.contains(translateAndReplaceServiceID) {
                        Text("setting.advance.translate_and_replace.service_unavailable")
                            .tag(translateAndReplaceServiceID)
                    }
                }
                Text("setting.advance.translate_and_replace.description")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .onAppear(perform: reloadTranslationReplacementServices)
                    .onReceive(NotificationCenter.default.publisher(for: .serviceHasUpdated)) { _ in
                        reloadTranslationReplacementServices()
                    }

                Toggle(isOn: $autoSelectAllTextFieldText) {
                    SettingRowLabel(
                        titleKey: "setting.advance.auto_select_all_text_field_text",
                        subtitleKey: "setting.advance.auto_select_all_text_field_text.description"
                    )
                }

                Toggle("setting.selection.auto_copy_selected_text", isOn: $autoCopySelectedText)

                Toggle(
                    "setting.advance.enable_remove_books_excerpt_info",
                    isOn: $enableRemoveBooksExcerptInfo
                )
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @State private var translateAndReplaceServiceIDs: [String] = []

    @Default(.enableForceGetSelectedText) private var enableForceGetSelectedText
    @Default(.forceGetSelectedTextType) private var forceGetSelectedTextType
    @Default(.preferAppleScriptAPI) private var preferAppleScriptAPI
    @Default(.enableCompatibilityReplace) private var enableCompatibilityReplace
    @Default(.translateAndReplaceServiceID) private var translateAndReplaceServiceID
    @Default(.autoSelectAllTextFieldText) private var autoSelectAllTextFieldText
    @Default(.autoCopySelectedText) private var autoCopySelectedText
    @Default(.enableRemoveBooksExcerptInfo) private var enableRemoveBooksExcerptInfo

    private func reloadTranslationReplacementServices() {
        translateAndReplaceServiceIDs = ActionManager.shared.translateAndReplaceServiceIDs
    }
}

#Preview {
    SelectionTab()
}
