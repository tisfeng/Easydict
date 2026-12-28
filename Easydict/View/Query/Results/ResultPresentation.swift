//
//  ResultPresentation.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Resolve rendering policy once per update, including partial results with a terminal OCR error.
struct ResultPresentation {
    // MARK: Lifecycle

    @MainActor
    init(_ row: ResultRowState) {
        let result = row.result
        let translation = result.translatedText
        let error = result.errorMessage.flatMap { $0.isEmpty ? nil : $0 }
        let streaming = row.service.isStream()
        let math = !streaming && error == nil && MarkdownLabel.containsMath(translation ?? "")
        self.canPlay = translation?.isEmpty == false
        self.canCopy = canPlay || result.copiedText?.isEmpty == false
        self.hasMarkdownToggle = streaming || (math && canPlay)
        self.hasAnki = AppConfiguration.shared
            .enableAnkiConnect && (result.dictionaryEntry != nil || row.usesDictionary)
            && AnkiTemplateRenderer.hasNoteContent(result)
        var pairedText: String?
        if row.service.windowType == .main, row.service.serviceType() == .youdao,
           error == nil, !hasMarkdownToggle, result.dictionaryEntry == nil, !result.isLoading,
           result.queryModel.actionType == .inputQuery, result.queryModel.ocrImage == nil,
           let response = result.raw as? YoudaoTranslateResponse, let translation {
            pairedText = response.interleavedText(source: result.queryText, translation: translation)
        }
        self.hasSentencePairs = pairedText != nil
        self.showsSentencePairs = hasSentencePairs && row.showsSentencePairs
        if row.showingDictionary {
            self.body = .dictionary
            return
        }
        let showHeadword = (result.dictionaryEntry != nil || result.isDictionaryDefinition) && !result.queryText.isEmpty
            && result.queryFromLanguage.isShortWord(result.queryText)
        let partial = result.isCombinedOCRFailure && canPlay
        let failure = partial ? nil : error
        let entry = result.dictionaryEntry.map { WordEntry($0, sections: result.youdaoSections) }
        let hiddenSections = result.youdaoSections != nil && entry?.lines.isEmpty == true
        let showTranslation = result.translatedResults?.isEmpty == false || error != nil || hiddenSections
        let text = showTranslation ? failure ?? translation ?? NSLocalizedString(
            "query.no_results_found",
            comment: ""
        ) :
            nil
        var prompt: (String, String)?
        if showTranslation, let url = result.promptURL, !url.isEmpty {
            prompt = (result.promptTitle.flatMap { $0.isEmpty ? nil : $0 } ?? url, url)
        }
        self.body = .text(TextContent(
            headword: showHeadword ? result.queryText : nil,
            warning: partial ? error : nil,
            translation: showsSentencePairs ? pairedText : text,
            markdown: failure == nil && row.markdown && (streaming || math),
            inset: result.isDictionaryDefinition ? 6 : 0,
            prompt: prompt,
            entry: hiddenSections ? nil : entry
        ))
    }

    // MARK: Internal

    struct TextContent {
        let headword: String?
        let warning: String?
        let translation: String?
        let markdown: Bool
        let inset: CGFloat
        let prompt: (title: String, url: String)?
        let entry: WordEntry?
    }

    enum Body {
        case dictionary
        case text(TextContent)
    }

    let body: Body
    let canPlay: Bool
    let canCopy: Bool
    let hasMarkdownToggle: Bool
    let hasAnki: Bool
    let hasSentencePairs: Bool
    let showsSentencePairs: Bool
}
