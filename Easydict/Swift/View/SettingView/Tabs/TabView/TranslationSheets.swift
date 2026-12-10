//
//  TranslationSheets.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

// MARK: - TranslationShortcutsSheet

/// Displays global non-OCR shortcuts and in-app shortcuts.
struct TranslationShortcutsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            ShortcutListSection("global_shortcut_setting", actions: additionalGlobalActions)
            ShortcutListSection("app_shortcut_setting", actions: ShortcutAction.appActions)
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    private var additionalGlobalActions: [ShortcutAction] {
        [
            .toggleAutoSelectText,
            .showMiniWindow,
            .pasteboardTranslate,
            .polishAndReplace,
            .translateAndReplace,
        ]
    }
}

// MARK: - SelectionAndReplacementSheet

/// Settings for query icon trigger conditions, text selection, and replacement.
struct SelectionAndReplacementSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                let minLengthBinding = Binding<Double>(
                    get: {
                        Double(min(50, max(0, autoShowQueryIconMinTextLength)))
                    },
                    set: { newValue in
                        autoShowQueryIconMinTextLength = min(50, max(0, Int(newValue)))
                    }
                )

                Group {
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

                    Text("setting.advance.auto_show_query_icon.condition.desc")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .disabled(!autoShowQueryIcon)
                .opacity(autoShowQueryIcon ? 1 : 0.6)

                Toggle("setting.advance.click_icon_query_info", isOn: $clickQuery)
            } header: {
                Text("setting.advance.mouse_select_query.header")
            }

            Section {
                Toggle(isOn: $enableForceGetSelectedText) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_force_get_selected_text",
                        subtitleKey: "setting.advance.enable_force_get_selected_text_desc"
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
                        subtitleKey: "setting.advance.prefer_applescript_api_desc"
                    )
                }

                Toggle(isOn: $enableCompatibilityReplace) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_compatibility_replace",
                        subtitleKey: "setting.advance.enable_compatibility_replace_desc"
                    )
                }

                Toggle(isOn: $autoSelectAllTextFieldText) {
                    SettingRowLabel(
                        titleKey: "setting.advance.auto_select_all_text_field_text",
                        subtitleKey: "setting.advance.auto_select_all_text_field_text_desc"
                    )
                }

                Toggle(
                    "setting.advance.enable_remove_books_excerpt_info",
                    isOn: $enableRemoveBooksExcerptInfo
                )
            } header: {
                Text("setting.advance.header.text_selection_and_replacement")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.autoShowQueryIcon) private var autoShowQueryIcon
    @Default(.autoShowQueryIconMinTextLength) private var autoShowQueryIconMinTextLength
    @Default(.clickQuery) private var clickQuery

    @Default(.enableForceGetSelectedText) private var enableForceGetSelectedText
    @Default(.forceGetSelectedTextType) private var forceGetSelectedTextType
    @Default(.preferAppleScriptAPI) private var preferAppleScriptAPI
    @Default(.enableCompatibilityReplace) private var enableCompatibilityReplace
    @Default(.autoSelectAllTextFieldText) private var autoSelectAllTextFieldText
    @Default(.enableRemoveBooksExcerptInfo) private var enableRemoveBooksExcerptInfo
}

// MARK: - WindowDisplaySheet

/// Settings for window types, positions, display rendering, and quick links.
struct WindowDisplaySheet: View {
    // MARK: Internal

    var body: some View {
        let enableMainWindowBinding = Binding<Bool>(
            get: { !hideMainWindow },
            set: { hideMainWindow = !$0 }
        )

        Form {
            Section {
                Picker(
                    "setting.advance.window.mouse_select_translate_window_type",
                    selection: $mouseSelectTranslateWindowType
                ) {
                    ForEach(EZWindowType.availableOptions, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    "setting.advance.window.shortcut_select_translate_window_type",
                    selection: $shortcutSelectTranslateWindowType
                ) {
                    ForEach(EZWindowType.availableOptions, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    "setting.advance.window.fixed_window_position",
                    selection: $fixedWindowPosition
                ) {
                    ForEach(EZShowWindowPosition.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    "setting.advance.window.mini_window_position",
                    selection: $miniWindowPosition
                ) {
                    ForEach(EZShowWindowPosition.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Toggle("setting.advance.pin_window_when_showing", isOn: $pinWindowWhenDisplayed)
                Toggle("setting.window.enable_main_window", isOn: enableMainWindowBinding)

                Picker(
                    "setting.advance.window.max_height_percentage",
                    selection: $maxWindowHeightPercentageValue
                ) {
                    ForEach(MaxWindowHeightPercentageOption.allCases) { option in
                        Text(option.title)
                            .tag(option)
                    }
                }
                .onChange(of: maxWindowHeightPercentageValue) { _ in
                    NotificationCenter.default.post(
                        name: .maxWindowHeightSettingsChanged,
                        object: nil
                    )
                }
            } header: {
                Text("setting.advance.window_management.header")
            }

            Section {
                Toggle(
                    "setting.general.display.enable_markdown_rendering",
                    isOn: $enableMarkdownRendering
                )
            } header: {
                Text("setting.general.display.header")
            } footer: {
                Text("setting.general.display.enable_markdown_rendering.description")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("show_google_quick_link", isOn: $showGoogleQuickLink)
                Toggle("show_eudic_quick_link", isOn: $showEudicQuickLink)
                Toggle("show_apple_dictionary_quick_link", isOn: $showAppleDictionaryQuickLink)
                Toggle("show_setting_quick_link", isOn: $showQuickActionButton)
            } header: {
                Text("setting.general.quick_link.header")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType
    @Default(.fixedWindowPosition) private var fixedWindowPosition
    @Default(.miniWindowPosition) private var miniWindowPosition
    @Default(.pinWindowWhenDisplayed) private var pinWindowWhenDisplayed
    @Default(.hideMainWindow) private var hideMainWindow
    @Default(.maxWindowHeightPercentage) private var maxWindowHeightPercentageValue

    @Default(.enableMarkdownRendering) private var enableMarkdownRendering

    @Default(.showGoogleQuickLink) private var showGoogleQuickLink
    @Default(.showEudicQuickLink) private var showEudicQuickLink
    @Default(.showAppleDictionaryQuickLink) private var showAppleDictionaryQuickLink
    @Default(.showQuickActionButton) private var showQuickActionButton
}

// MARK: - LanguageAndSpeechSheet

/// Settings for language detection and text-to-speech playback.
struct LanguageAndSpeechSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Picker(
                    "setting.general.language.language_detect_optimize",
                    selection: $languageDetectOptimize
                ) {
                    ForEach(LanguageDetectOptimize.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                LabeledContent("setting.advance.min_classical_chinese_text_detect_length") {
                    TextField(
                        text: $minClassicalChineseTextDetectLength,
                        prompt: Text(verbatim: "\(AppConstants.minClassicalChineseLength)")
                    ) {
                        EmptyView()
                    }
                    .frame(width: 100)
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: minClassicalChineseTextDetectLength) { newValue in
                        minClassicalChineseTextDetectLength = newValue.filter { $0.isNumber }
                        logInfo(
                            "Min classical Chinese text detect length: \(minClassicalChineseTextDetectLength)"
                        )
                    }
                }

                Toggle("setting.advance.enable_beta_feature", isOn: $enableBetaFeature)
            } header: {
                Text("setting.general.query_language.header")
            }

            Section {
                Picker("setting.advance.default_tts_service", selection: $defaultTTSServiceType) {
                    ForEach(TTSServiceType.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Toggle(isOn: $preferYoudaoTTSForEnglishWord) {
                    SettingRowLabel(
                        titleKey: "setting.advance.prefer_youdao_tts_for_english_word",
                        subtitleKey: "setting.advance.prefer_youdao_tts_for_english_word_desc"
                    )
                }

                Toggle("setting.general.voice.auto_play_word_audio", isOn: $autoPlayAudio)

                Picker("setting.general.voice.english_pronunciation", selection: $pronunciation) {
                    ForEach(EnglishPronunciation.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }
            } header: {
                Text("setting.translation.speech.header")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.languageDetectOptimize) private var languageDetectOptimize
    @Default(.minClassicalChineseTextDetectLength) private var minClassicalChineseTextDetectLength
    @Default(.enableBetaFeature) private var enableBetaFeature

    @Default(.defaultTTSServiceType) private var defaultTTSServiceType
    @Default(.preferYoudaoTTSForEnglishWord) private var preferYoudaoTTSForEnglishWord
    @Default(.autoPlayAudio) private var autoPlayAudio
    @Default(.pronunciation) private var pronunciation
}

// MARK: - TranslationBehaviorSheet

/// Settings for input box behavior, auto query/copy, and query text processing.
struct TranslationBehaviorSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle("clear_input_when_translating", isOn: $clearInput)
                Toggle(
                    "keep_prev_result_when_selected_text_is_empty",
                    isOn: $keepPrevResultWhenEmpty
                )
                Toggle(
                    "select_query_text_when_window_activate",
                    isOn: $selectQueryTextWhenWindowActivate
                )
            } header: {
                Text("setting.general.input.header")
            }

            Section {
                Toggle("auto_query_pasted_text", isOn: $autoQueryPastedText)
                Toggle("auto_query_when_text_changed", isOn: $autoQueryWhenTextChanged)
            } header: {
                Text("setting.general.auto_query.header")
            }

            Section {
                Toggle("auto_copy_selected_text", isOn: $autoCopySelectedText)
                Toggle("auto_copy_first_translated_text", isOn: $autoCopyFirstTranslatedText)
            } header: {
                Text("setting.general.auto_copy.header")
            }

            Section {
                Toggle(
                    "setting.advance.automatically_replace_newline_with_space",
                    isOn: $replaceNewlineWithSpace
                )
                Toggle(
                    "setting.advance.automatically_remove_code_comment_symbols",
                    isOn: $automaticallyRemoveCodeCommentSymbols
                )
                Toggle(
                    "setting.advance.automatically_split_words",
                    isOn: $automaticWordSegmentation
                )
            } header: {
                Text("setting.advance.header.query_text_processing")
            } footer: {
                Text("setting.advance.footer.query_text_processing_desc")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.clearQueryWhenInputTranslate) private var clearInput
    @Default(.keepPrevResultWhenSelectTranslateTextIsEmpty) private var keepPrevResultWhenEmpty
    @Default(.selectQueryTextWhenWindowActivate) private var selectQueryTextWhenWindowActivate

    @Default(.autoQueryPastedText) private var autoQueryPastedText
    @Default(.autoQueryWhenTextChanged) private var autoQueryWhenTextChanged

    @Default(.autoCopySelectedText) private var autoCopySelectedText
    @Default(.autoCopyFirstTranslatedText) private var autoCopyFirstTranslatedText

    @Default(.replaceNewlineWithSpace) private var replaceNewlineWithSpace
    @Default(.automaticallyRemoveCodeCommentSymbols) private var automaticallyRemoveCodeCommentSymbols
    @Default(.automaticWordSegmentation) private var automaticWordSegmentation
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

    @Default(.autoShowQueryIconExcludedLanguages) private var excludedLanguages

    private var summary: String {
        guard !excludedLanguages.isEmpty else {
            return String(localized: "setting.advance.auto_show_query_icon.condition.language.none")
        }
        return excludedLanguages
            .sorted { $0.rawValue < $1.rawValue }
            .map { "\($0.flagEmoji) \($0.localizedName)" }
            .joined(separator: ", ")
    }

    private var languageOptions: some View {
        ForEach(Language.allAvailableOptions, id: \.rawValue) { language in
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
                Text(verbatim: "\(language.flagEmoji) \(language.localizedName)")
            }
        }
    }
}
