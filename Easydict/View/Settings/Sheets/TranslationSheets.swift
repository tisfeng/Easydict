//
//  TranslationSheets.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - TranslationShortcutsSheet

/// Displays global non-OCR shortcuts and in-app shortcuts.
struct TranslationShortcutsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            ShortcutListSection("setting.shortcuts.global", actions: additionalGlobalActions)
            ShortcutListSection("setting.shortcuts.app", actions: ShortcutAction.appActions)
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
                .onChange(of: maxWindowHeightPercentageValue) {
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
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("setting.general.quick_link.show_google", isOn: $showGoogleQuickLink)
                Toggle("setting.general.quick_link.show_eudic", isOn: $showEudicQuickLink)
                Toggle("setting.general.quick_link.show_apple_dictionary", isOn: $showAppleDictionaryQuickLink)
                Toggle("setting.general.quick_link.show_screenshot_ocr", isOn: $showScreenshotOCRQuickLink)
                Toggle("setting.general.quick_link.show_quick_action", isOn: $showQuickActionButton)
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
    @Default(.showScreenshotOCRQuickLink) private var showScreenshotOCRQuickLink
    @Default(.showQuickActionButton) private var showQuickActionButton
}

// MARK: - LanguageDetectionSheet

struct LanguageDetectionSheet: View {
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
                    .onChange(of: minClassicalChineseTextDetectLength) { _, newValue in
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
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.languageDetectOptimize) private var languageDetectOptimize
    @Default(.minClassicalChineseTextDetectLength) private var minClassicalChineseTextDetectLength
    @Default(.enableBetaFeature) private var enableBetaFeature
}

// MARK: - SpeechSettingsSheet

struct SpeechSettingsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                LabeledContent("setting.speech.rate") {
                    Slider(value: $rate, in: 0.6 ... 1.6, step: 0.1)
                        .frame(width: 190)
                        .accessibilityLabel(Text("setting.speech.rate"))
                        .accessibilityValue(Text(rateLabel))
                    Text(rateLabel)
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                    Button {
                        Defaults.reset(.speechRate)
                    } label: {
                        Image(systemSymbol: .arrowCounterclockwise)
                    }
                    .buttonStyle(.borderless)
                    .help("setting.speech.rate.reset")
                    .accessibilityLabel(Text("setting.speech.rate.reset"))
                    .opacity(isDefaultRate ? 0 : 1)
                    .disabled(isDefaultRate)
                }

                Picker("setting.advance.default_tts_service", selection: primaryService) {
                    ForEach(TTSServiceType.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(selection: $fallbackService) {
                    ForEach(TTSServiceType.allCases.filter { $0 != defaultTTSServiceType }, id: \.self) { option in
                        Text(option.localizedStringResource).tag(option)
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.speech.fallback",
                        subtitleKey: "setting.speech.fallback.description"
                    )
                }
            }

            Section("setting.speech.english") {
                Picker(selection: $wordService) {
                    Text("setting.speech.follow").tag(TTSServiceType?.none)
                    Divider()
                    ForEach(TTSServiceType.allCases, id: \.self) { option in
                        Text(option.localizedStringResource).tag(Optional(option))
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.speech.word",
                        subtitleKey: "setting.speech.word.description"
                    )
                }
                Picker("setting.general.voice.english_pronunciation", selection: $pronunciation) {
                    ForEach(EnglishPronunciation.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource).tag(option)
                    }
                }
                Toggle("setting.general.voice.auto_play_word_audio", isOn: $autoPlayAudio)
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TTSServiceType.offline.localizedStringResource)
                        Text(verbatim: previewText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Picker("setting.speech.voice", selection: $voice) {
                        ForEach(MiliVoice.allCases, id: \.self) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: voice) { preview?.stop() }
                    Button {
                        togglePreview()
                    } label: {
                        Image(systemSymbol: preview != nil ? .stopFill : .speakerWave2)
                            .frame(width: 20)
                    }
                    .help(previewAction)
                    .accessibilityLabel(previewAction)
                }
            } header: {
                Text("setting.speech.offline.header")
            } footer: {
                VStack(alignment: .leading, spacing: 0) {
                    Text("setting.speech.offline.description")
                    Text("setting.speech.offline.unsupported")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onDisappear { preview?.stop() }
    }

    // MARK: Private

    @State private var preview: PronunciationPlayer?

    private let previewText = "欢迎使用 Easydict，让语言不再成为交流的障碍。"

    @Default(.speechRate) private var rate
    @Default(.offlineVoice) private var voice
    @Default(.defaultTTSServiceType) private var defaultTTSServiceType
    @Default(.fallbackTTSService) private var fallbackService
    @Default(.englishWordTTSService) private var wordService
    @Default(.autoPlayAudio) private var autoPlayAudio
    @Default(.pronunciation) private var pronunciation

    private var primaryService: Binding<TTSServiceType> {
        Binding(get: { defaultTTSServiceType }, set: { newValue in
            if newValue == fallbackService { fallbackService = defaultTTSServiceType }
            defaultTTSServiceType = newValue
        })
    }

    private var previewAction: Text {
        preview != nil ? Text("query.stop_play_audio") : Text("setting.speech.preview")
    }

    private var rateLabel: String { rate.formatted(.number.precision(.fractionLength(1))) + "×" }
    private var isDefaultRate: Bool { abs(rate - 1) < 0.001 }

    private func togglePreview() {
        if let preview {
            preview.stop()
            return
        }
        let player = PronunciationPlayer()
        player.playingBlock = { [binding = $preview] playing in
            if !playing { binding.wrappedValue = nil }
        }
        preview = player
        player.preview(previewText)
    }
}

// MARK: - TranslationBehaviorSheet

/// Settings for input box behavior and query text processing.
struct TranslationBehaviorSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle("setting.translation.clear_input_when_translating", isOn: $clearInput)
                Toggle(
                    "setting.translation.keep_prev_result_when_selected_text_is_empty",
                    isOn: $keepPrevResultWhenEmpty
                )
                Toggle(
                    "setting.translation.select_query_text_when_window_activate",
                    isOn: $selectQueryTextWhenWindowActivate
                )
            } header: {
                Text("setting.general.input.header")
            }

            Section {
                Toggle("setting.translation.auto_query_pasted_text", isOn: $autoQueryPastedText)
                Toggle("setting.translation.auto_query_when_text_changed", isOn: $autoQueryWhenTextChanged)
                Toggle("setting.translation.auto_copy_first_translated_text", isOn: $autoCopyFirstTranslatedText)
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
                Text("setting.advance.footer.query_text_processing.description")
                    .font(.subheadline)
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
