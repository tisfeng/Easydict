//
//  AdvancedTab.swift
//  Easydict
//
//  Created by tisfeng on 2024/1/23.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - AdvancedTab

struct AdvancedTab: View {
    // MARK: Internal

    // Query text processing
    @Default(.replaceNewlineWithSpace) var replaceNewlineWithSpace: Bool
    @Default(.automaticallyRemoveCodeCommentSymbols) var automaticallyRemoveCodeCommentSymbols: Bool
    @Default(.automaticWordSegmentation) var automaticWordSegmentation: Bool

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enableBetaFeature) {
                    AdvancedTabItemView(
                        color: .blue,
                        icon: .hammerFill,
                        labelText: "setting.advance.enable_beta_feature"
                    )
                }
            }

            // Items image color order: blue, green, orange, purple, red, mint, yellow, cyan, indigo

            // General settings section
            Section {
                Picker(
                    selection: $defaultTTSServiceType,
                    label: AdvancedTabItemView(
                        color: .blue,
                        icon: .ellipsisBubbleFill,
                        labelText: "setting.advance.default_tts_service"
                    )
                ) {
                    ForEach(TTSServiceType.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }
                Toggle(isOn: $preferYoudaoTTSForEnglishWord) {
                    AdvancedTabItemView(
                        color: .indigo,
                        icon: .waveform,
                        labelText: "setting.advance.prefer_youdao_tts_for_english_word",
                        subtitleText: "setting.advance.prefer_youdao_tts_for_english_word_desc"
                    )
                }
                LabeledContent {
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
                } label: {
                    AdvancedTabItemView(
                        color: .purple,
                        icon: .book,
                        labelText: "setting.advance.min_classical_chinese_text_detect_length"
                    )
                }
            } header: {
                Text("setting.advance.header.general_settings")
            }

            // Mouse query icon
            Section {
                let minLengthBinding = Binding<Double>(
                    get: {
                        Double(min(50, max(0, autoShowQueryIconMinTextLength)))
                    },
                    set: { newValue in
                        autoShowQueryIconMinTextLength = min(50, max(0, Int(newValue)))
                    }
                )

                Toggle(isOn: $autoShowQueryIcon) {
                    AdvancedTabItemView(
                        color: .blue,
                        icon: .cursorarrowRays,
                        labelText: "setting.advance.auto_show_query_icon"
                    )
                }

                Group {
                    LabeledContent {
                        ExcludedLanguagesMenu()
                    } label: {
                        Text("setting.advance.auto_show_query_icon.condition.language")
                    }

                    LabeledContent {
                        HStack(spacing: 8) {
                            Slider(value: minLengthBinding, in: 0 ... 50, step: 10)
                            Text("\(autoShowQueryIconMinTextLength)")
                                .frame(width: 32, alignment: .trailing)
                                .monospacedDigit()
                        }
                    } label: {
                        Text("setting.advance.auto_show_query_icon.condition.min_length")
                    }

                    Text("setting.advance.auto_show_query_icon.condition.desc")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 28)
                .disabled(!autoShowQueryIcon)
                .opacity(autoShowQueryIcon ? 1 : 0.6)

                Toggle(isOn: $clickQuery) {
                    AdvancedTabItemView(
                        color: .green,
                        icon: .cursorarrowClick,
                        labelText: "setting.advance.click_icon_query_info"
                    )
                }
            } header: {
                Text("setting.advance.mouse_select_query.header")
            }

            // Force get selected text and replace text
            Section {
                Toggle(isOn: $enableForceGetSelectedText) {
                    AdvancedTabItemView(
                        color: .blue,
                        icon: .characterCursorIbeam,
                        labelText: "setting.advance.enable_force_get_selected_text",
                        subtitleText: "setting.advance.enable_force_get_selected_text_desc"
                    )
                }

                Picker(
                    selection: $forceGetSelectedTextType,
                    label: AdvancedTabItemView(
                        color: .green,
                        icon: .highlighter,
                        labelText: "setting.advance.force_get_selected_text_type"
                    )
                ) {
                    ForEach(ForceGetSelectedTextType.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Toggle(isOn: $preferAppleScriptAPI) {
                    AdvancedTabItemView(
                        color: .orange,
                        icon: .applescript,
                        labelText: "setting.advance.prefer_applescript_api",
                        subtitleText: "setting.advance.prefer_applescript_api_desc"
                    )
                }
                Toggle(isOn: $enableCompatibilityReplace) {
                    AdvancedTabItemView(
                        color: .purple,
                        icon: .arrowForwardSquare,
                        labelText: "setting.advance.enable_compatibility_replace",
                        subtitleText: "setting.advance.enable_compatibility_replace_desc"
                    )
                }
                Picker("setting.advance.translate_and_replace.service", selection: $translateAndReplaceServiceID) {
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
                    AdvancedTabItemView(
                        color: .red,
                        icon: .checkmarkSquare,
                        labelText: "setting.advance.auto_select_all_text_field_text",
                        subtitleText: "setting.advance.auto_select_all_text_field_text_desc"
                    )
                }
                Toggle(isOn: $enableRemoveBooksExcerptInfo) {
                    AdvancedTabItemView(
                        color: .mint,
                        icon: .book,
                        labelText: "setting.advance.enable_remove_books_excerpt_info"
                    )
                }
            } header: {
                Text("setting.advance.header.text_selection_and_replacement")
            }

            // Query text processing
            Section {
                Toggle(isOn: $replaceNewlineWithSpace) {
                    AdvancedTabItemView(
                        color: .blue,
                        icon: .arrowForwardSquare,
                        labelText: "setting.advance.automatically_replace_newline_with_space"
                    )
                }
                Toggle(isOn: $automaticallyRemoveCodeCommentSymbols) {
                    AdvancedTabItemView(
                        color: .green,
                        icon: .chevronLeftForwardslashChevronRight,
                        labelText: "setting.advance.automatically_remove_code_comment_symbols"
                    )
                }
                Toggle(isOn: $automaticWordSegmentation) {
                    AdvancedTabItemView(
                        color: .orange,
                        icon: .textWordSpacing,
                        labelText: "setting.advance.automatically_split_words"
                    )
                }
            } header: {
                Text("setting.advance.header.query_text_processing")
            } footer: {
                HStack {
                    Text("setting.advance.footer.query_text_processing_desc")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 10)

                    Spacer()
                }
            }

            // OCR settings section
            Section {
                Picker("setting.advance.ocr_service", selection: $ocrServiceID) {
                    Text("setting.advance.ocr_service.apple").tag(ServiceType.apple.rawValue)
                    ForEach(DetectManager.ocrServiceIDs, id: \.self) { identifier in
                        if let metadata = QueryServiceFactory.shared.metadata(withTypeId: identifier) {
                            Text(metadata.title).tag(identifier)
                        }
                    }
                }
                Text("setting.advance.ocr_service.description")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .onAppear {
                        if !DetectManager.ocrServiceIDs.contains(ocrServiceID) {
                            ocrServiceID = ServiceType.apple.rawValue
                        }
                    }
                Toggle(isOn: $enableYoudaoOCR) {
                    AdvancedTabItemView(
                        color: .blue,
                        icon: .circleRectangleFilledPatternDiagonalline,
                        labelText: "setting.advance.enable_youdao_ocr",
                        subtitleText: "setting.advance.enable_youdao_ocr_desc"
                    )
                }
                Toggle(isOn: $enableOCRTextNormalization) {
                    AdvancedTabItemView(
                        color: .green,
                        icon: .docViewfinder,
                        labelText: "setting.advance.enable_ocr_text_normalization",
                        subtitleText: "setting.advance.enable_ocr_text_normalization_desc"
                    )
                }

                Toggle(isOn: $showOCRMenuItems) {
                    AdvancedTabItemView(
                        color: .orange,
                        icon: .textAndCommandMacwindow,
                        labelText: "setting.advance.show_ocr_menu_items",
                        subtitleText: "setting.advance.show_ocr_menu_items_desc"
                    )
                }

                Toggle(isOn: $isScreenshotTipLayerHidden) {
                    AdvancedTabItemView(
                        color: .purple,
                        icon: .lightbulbFill,
                        labelText: "setting.advance.hide_screenshot_tip_layer",
                        subtitleText: "setting.advance.hide_screenshot_tip_layer_desc"
                    )
                }
            } header: {
                Text("setting.advance.header.ocr_settings")
            }

            // Windows management
            Section {
                Picker(
                    selection: $mouseSelectTranslateWindowType,
                    label: AdvancedTabItemView(
                        color: .blue,
                        icon: .cursorarrowRays,
                        labelText: "setting.advance.window.mouse_select_translate_window_type"
                    )
                ) {
                    ForEach(EZWindowType.availableOptions, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    selection: $shortcutSelectTranslateWindowType,
                    label: AdvancedTabItemView(
                        color: .green,
                        icon: .keyboardFill,
                        labelText: "setting.advance.window.shortcut_select_translate_window_type"
                    )
                ) {
                    ForEach(EZWindowType.availableOptions, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    selection: $fixedWindowPosition,
                    label: AdvancedTabItemView(
                        color: .orange,
                        icon: .textAndCommandMacwindow,
                        labelText: "setting.advance.window.fixed_window_position"
                    )
                ) {
                    ForEach(EZShowWindowPosition.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Picker(
                    selection: $miniWindowPosition,
                    label: AdvancedTabItemView(
                        color: .purple,
                        icon: .macwindow,
                        labelText: "setting.advance.window.mini_window_position"
                    )
                ) {
                    ForEach(EZShowWindowPosition.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                Toggle(isOn: $pinWindowWhenDisplayed) {
                    AdvancedTabItemView(
                        color: .red,
                        icon: .pinFill,
                        labelText: "setting.advance.pin_window_when_showing"
                    )
                }

                Toggle(isOn: $hideMainWindow) {
                    AdvancedTabItemView(
                        color: .mint,
                        icon: .eyeSlashFill,
                        labelText: "setting.advance.hide_main_window"
                    )
                }

                Picker(
                    selection: $maxWindowHeightPercentageValue,
                    label: AdvancedTabItemView(
                        color: .yellow,
                        icon: .arrowUpAndDown,
                        labelText: "setting.advance.window.max_height_percentage"
                    )
                ) {
                    ForEach(MaxWindowHeightPercentageOption.allCases) { option in
                        Text(option.title)
                            .tag(option)
                    }
                    .onChange(of: maxWindowHeightPercentageValue) { _ in
                        // Post notification when max window height percentage changes
                        NotificationCenter.default.post(
                            name: .maxWindowHeightSettingsChanged, object: nil
                        )
                    }
                }

            } header: {
                Text("setting.advance.window_management.header")
            }

            // HTTP server
            Section {
                Toggle(isOn: $enableHTTPServer) {
                    AdvancedTabItemView(
                        color: getHttpIconColor(),
                        icon: .network,
                        labelText: "setting.advance.enable_http_server"
                    )
                }

                LabeledContent {
                    TextField(text: $httpPort, prompt: Text(verbatim: "8080")) {
                        EmptyView()
                    }
                    .frame(width: 100)
                    .fixedSize(horizontal: true, vertical: false)
                    // Add onChange modifier to filter input
                    .onChange(of: httpPort) { newValue in
                        httpPort = newValue.filter { $0.isNumber }
                    }
                } label: {
                    AdvancedTabItemView(
                        color: getHttpIconColor(),
                        icon: .externaldriveConnectedToLineBelow,
                        labelText: "setting.advance.http_port",
                        subtitleText: "setting.advance.http_port_desc"
                    )
                }
            } header: {
                Text("setting.advance.header.http_server")
            }

            AdvancedTabAnkiSection()
            // Vocabulary notebook
            Section {
                Toggle(isOn: $enableVocabularyNotebook) {
                    AdvancedTabItemView(
                        color: .brown,
                        icon: .bookClosed,
                        labelText: "setting.advance.vocabulary_notebook",
                        subtitleText: "setting.advance.vocabulary_notebook_desc"
                    )
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        Text(displayedVocabularyNotebookDirectory)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Button {
                            chooseVocabularyNotebookDirectory()
                        } label: {
                            Text("setting.advance.vocabulary_notebook_choose_directory")
                        }
                    }
                } label: {
                    AdvancedTabItemView(
                        color: .brown,
                        icon: .folderFill,
                        labelText: "setting.advance.vocabulary_notebook_directory"
                    )
                }
                .disabled(!enableVocabularyNotebook)
            } header: {
                Text("setting.advance.header.vocabulary_notebook")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @State private var translateAndReplaceServiceIDs: [String] = []

    @Default(.enableBetaFeature) private var enableBetaFeature

    @Default(.defaultTTSServiceType) private var defaultTTSServiceType
    @Default(.preferYoudaoTTSForEnglishWord) private var preferYoudaoTTSForEnglishWord
    @Default(.ocrServiceID) private var ocrServiceID
    @Default(.enableYoudaoOCR) private var enableYoudaoOCR
    @Default(.enableCompatibilityReplace) private var enableCompatibilityReplace
    @Default(.translateAndReplaceServiceID) private var translateAndReplaceServiceID
    @Default(.minClassicalChineseTextDetectLength) private var minClassicalChineseTextDetectLength
    @Default(.enableOCRTextNormalization) private var enableOCRTextNormalization
    @Default(.showOCRMenuItems) private var showOCRMenuItems
    @Default(.isScreenshotTipLayerHidden) private var isScreenshotTipLayerHidden
    @Default(.autoSelectAllTextFieldText) private var autoSelectAllTextFieldText
    @Default(.preferAppleScriptAPI) private var preferAppleScriptAPI

    // Force get selected text
    @Default(.enableForceGetSelectedText) private var enableForceGetSelectedText
    @Default(.forceGetSelectedTextType) private var forceGetSelectedTextType

    // mouse select from Books.app
    @Default(.enableRemoveBooksExcerptInfo) private var enableRemoveBooksExcerptInfo

    // Mouse select query
    @Default(.autoShowQueryIcon) private var autoShowQueryIcon
    @Default(.autoShowQueryIconMinTextLength) private var autoShowQueryIconMinTextLength
    @Default(.clickQuery) private var clickQuery

    // Windows management
    @Default(.fixedWindowPosition) private var fixedWindowPosition
    @Default(.miniWindowPosition) private var miniWindowPosition
    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType
    @Default(.pinWindowWhenDisplayed) private var pinWindowWhenDisplayed
    @Default(.hideMainWindow) private var hideMainWindow

    @Default(.enableHTTPServer) private var enableHTTPServer
    @Default(.httpPort) private var httpPort

    @Default(.enableVocabularyNotebook) private var enableVocabularyNotebook
    @Default(.vocabularyNotebookDirectory) private var vocabularyNotebookDirectory

    @Default(.maxWindowHeightPercentage) private var maxWindowHeightPercentageValue

    /// The directory path shown in the picker row, or a placeholder when unset.
    private var displayedVocabularyNotebookDirectory: String {
        vocabularyNotebookDirectory.isEmpty
            ? String(localized: "setting.advance.vocabulary_notebook_directory_placeholder")
            : vocabularyNotebookDirectory
    }

    private func reloadTranslationReplacementServices() {
        translateAndReplaceServiceIDs = ActionManager.shared.translateAndReplaceServiceIDs
    }

    /// Returns Color.green if `enableHTTPServer` is true, returns Color.red otherwise.
    private func getHttpIconColor() -> Color {
        enableHTTPServer ? .green : .red
    }

    /// Presents an `NSOpenPanel` for choosing the vocabulary notebook directory.
    private func chooseVocabularyNotebookDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "setting.advance.vocabulary_notebook_choose_directory")

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        let directory = url.path
        guard FileManager.default.isWritableFile(atPath: directory) else {
            let alert = NSAlert()
            alert.messageText = String(
                localized: "setting.advance.vocabulary_notebook_directory_not_writable"
            )
            alert.addButton(withTitle: String(localized: "ok"))
            alert.runModal()
            return
        }

        vocabularyNotebookDirectory = directory
    }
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

#Preview {
    AdvancedTab()
}
