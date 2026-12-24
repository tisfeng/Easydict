//
//  TranslationSheets.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation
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
            .translateAndReplace,
            .polishAndReplace,
        ]
    }
}

// MARK: - WindowDisplaySheet

/// Settings for window positions, display rendering, and quick links.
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
                    "setting.advance.window.fixed_window_position",
                    selection: $fixedWindowPosition
                ) {
                    ForEach(WindowPosition.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    "setting.advance.window.mini_window_position",
                    selection: $miniWindowPosition
                ) {
                    ForEach(WindowPosition.allCases, id: \.rawValue) { option in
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
                    ForEach(WindowHeightLimit.allCases) { option in
                        Text(option.title)
                            .tag(option.rawValue)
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

/// Settings for input box behavior and query text processing.
struct TranslationBehaviorSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle("clear_input_when_translating", isOn: $clearInput)
                Toggle("setting.general.input.enable_append_mode", isOn: $enableAppendMode)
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
                Toggle("auto_copy_first_translated_text", isOn: $autoCopyFirstTranslatedText)
            } header: {
                Text("setting.general.auto_query.header")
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

    @Default(.autoQueryPastedText) private var autoQueryPastedText
    @Default(.autoQueryWhenTextChanged) private var autoQueryWhenTextChanged
    @Default(.autoCopyFirstTranslatedText) private var autoCopyFirstTranslatedText

    @Default(.clearQueryWhenInputTranslate) private var clearInput
    @Default(.enableAppendMode) private var enableAppendMode
    @Default(.keepPrevResultWhenSelectTranslateTextIsEmpty) private var keepPrevResultWhenEmpty
    @Default(.selectQueryTextWhenWindowActivate) private var selectQueryTextWhenWindowActivate

    @Default(.replaceNewlineWithSpace) private var replaceNewlineWithSpace
    @Default(.automaticallyRemoveCodeCommentSymbols) private var automaticallyRemoveCodeCommentSymbols
    @Default(.automaticWordSegmentation) private var automaticWordSegmentation
}

// MARK: - WindowHeightLimit

private enum WindowHeightLimit: Int, CaseIterable, Identifiable {
    case twenty = 20
    case thirty = 30
    case forty = 40
    case fifty = 50
    case sixty = 60
    case seventy = 70
    case eighty = 80
    case ninety = 90
    case oneHundred = 100

    // MARK: Internal

    var id: Int { rawValue }

    var title: String {
        "\(rawValue)%"
    }
}
