//
//  YoudaoService.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/1.
//  Copyright © 2025 izual. All rights reserved.
//

import Alamofire
import AppKit
import CryptoKit
import CryptoSwift
import Defaults
import Foundation
import SwiftUI

// MARK: - Constants

let kYoudaoTranslateURL = "https://fanyi.youdao.com"
let kYoudaoDictURL = "https://dict.youdao.com"

// MARK: - YoudaoService

class YoudaoService: QueryService {
    // MARK: Internal

    override var languageCodes: [TranslationLanguage: String] { Self.providerCodes }

    var headers: HTTPHeaders {
        [
            "User-Agent": AppConstants.userAgent,
            "Referer": kYoudaoTranslateURL,
            "Cookie": "OUTFOX_SEARCH_USER_ID=1796239350@10.110.96.157;",
        ]
    }

    // TODO: refactor QueryService, move these keys to QueryService
    var translationKey: Defaults.Key<String> {
        stringDefaultsKey(.translation, defaultValue: "1")
    }

    var sentenceKey: Defaults.Key<String> {
        stringDefaultsKey(.sentence, defaultValue: "1")
    }

    var dictionaryKey: Defaults.Key<String> {
        stringDefaultsKey(.dictionary, defaultValue: "1")
    }

    override func serviceType() -> ServiceType {
        .youdao
    }

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .none
    }

    override func link() -> String {
        kYoudaoTranslateURL
    }

    /**
     Youdao word link, support 4 languages: en, ja, ko, fr, and to Chinese. https://www.youdao.com/result?word=good&lang=en

     means: en <-> zh-CHS, ja <-> zh-CHS, ko <-> zh-CHS, fr <-> zh-CHS, if language not in this list, then return nil.
     */
    override func wordLink(_ queryModel: QueryModel) -> String? {
        let encodedWord = queryModel.queryText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let foreignLanguage = dictionaryLanguage(
            from: queryModel.queryFromLanguage, to: queryModel.queryTargetLanguage
        ) else {
            return link()
        }
        return "\(kYoudaoDictURL)/result?word=\(encodedWord)&lang=\(foreignLanguage)"
    }

    override func name() -> String {
        NSLocalizedString("service.youdao.name", comment: "")
    }

    /// Returns the toggles for the optional sections of Youdao word results.
    override func configurationListItems() -> Any? {
        YoudaoDictionaryConfigurationView()
    }

    override func intelligentQueryTextType() -> QueryTextType {
        AppConfiguration.shared.intelligentQueryTextTypeForServiceType(serviceType())
    }

    // TODO: add configuration UI
    override func supportedQueryType() -> QueryTextType {
        var typeOptions: QueryTextType = []

        let isTranslationEnabled = Defaults[translationKey].boolValue
        let isSentenceEnabled = Defaults[sentenceKey].boolValue
        let isDictionaryEnabled = Defaults[dictionaryKey].boolValue

        if isTranslationEnabled {
            typeOptions.insert(.translation)
        }
        if isSentenceEnabled {
            typeOptions.insert(.sentence)
        }
        if isDictionaryEnabled {
            typeOptions.insert(.dictionary)
        }

        return typeOptions
    }

    /// Translate text using Youdao API.
    override func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        guard !text.isEmpty else {
            throw QueryError(type: .parameter, message: "Translation text is empty")
        }

        let generation = QueryService.queryGeneration ?? updateResultLock.withLock { resultGeneration }
        try Task.checkCancellation()

        // A missing dictionary or an unsupported word pair must not cancel the web translation.
        // Neither request writes to the shared result until both responses are available.
        let shouldQueryDictionary = supportedQueryType().contains(.dictionary)
            && dictionaryLanguage(from: from, to: to) != nil
        async let web = webTranslate(text: text, from: from, to: to)
        let dictionary: YoudaoDictResponseV4?
        let translation: YoudaoTranslateResponse?
        var dictionaryError: Error?
        var translationError: Error?
        if shouldQueryDictionary {
            do {
                dictionary = try await queryDictionaryV4(text: text, from: from, to: to)
            } catch {
                dictionary = nil
                dictionaryError = error
            }
        } else {
            dictionary = nil
        }
        do {
            translation = try await web
        } catch {
            translation = nil
            translationError = error
        }

        return try updateResultLock.withLock {
            try Task.checkCancellation()
            guard generation == resultGeneration else { throw CancellationError() }
            let output = result ?? QueryResult()
            output.queryText = text
            output.from = from
            output.to = to
            if let dictionary { output.update(dictV4: dictionary) }
            if let translation {
                let lines = translation.translatedLines
                if lines.contains(where: { !$0.trim().isEmpty }) {
                    output.translatedResults = lines
                }
                output.raw = translation
            }
            if !output.hasTranslatedResult, let failure = translationError ?? dictionaryError {
                throw failure
            }
            return output
        }
    }

    /// Generate audio URL using Youdao TTS.
    override func textToAudio(
        _ text: String,
        fromLanguage from: TranslationLanguage,
        accent: String?
    ) async throws
        -> String? {
        guard !text.isEmpty else {
            throw QueryError(type: .parameter, message: "Translation text is empty")
        }

        /**
         It seems that the Youdao TTS audio will auto trim to 600 chars.
         https://dict.youdao.com/dictvoice?audio=Ukraine%20may%20get%20another%20Patriot%20battery.&le=en

         Sogou language codes are the same as Youdaos.
         https://fanyi.sogou.com/reventondc/synthesis?text=class&speed=1&lang=enS&from=translateweb&speaker=6
         */

        let language = getTTSLanguageCode(from, accent: accent)
        let encodedText = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""

        // uk: type=1, us: type=2
        let accentType = accent == "uk" ? "1" : "2"
        let audioURL = "\(kYoudaoDictURL)/dictvoice?audio=\(encodedText)&le=\(language)&type=\(accentType)"
        return audioURL
    }

    override func getTTSLanguageCode(_ language: TranslationLanguage, accent: String?) -> String {
        if language.isChinese {
            return "zh"
        }
        return super.getTTSLanguageCode(language, accent: accent)
    }

    /// Perform OCR using Youdao service.
    override func ocr(
        _ image: NSImage,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> OCRResult? {
        try await ocr(image: image, from: from, to: to)
    }

    /// Perform OCR and translation using Youdao service.
    override func ocrAndTranslate(
        _ image: NSImage,
        from: TranslationLanguage,
        to: TranslationLanguage,
        ocrSuccess: @escaping (OCRResult, Bool) -> ()
    ) async throws
        -> (OCRResult?, QueryResult?) {
        let result = try await ocrAndTranslate(
            image: image,
            from: from,
            to: to,
            ocrSuccess: ocrSuccess
        )
        return (result.ocrResult, result.queryResult)
    }

    // MARK: Private

    /// Follows the Youdao web translation API used by this service.
    /// Do not extend this list from the official text translation API docs.
    private static let providerCodes: [TranslationLanguage: String] = [
        .simplifiedChinese: "zh-CHS",
        .traditionalChinese: "zh-CHT",
        .english: "en",
        .japanese: "ja",
        .korean: "ko",
        .french: "fr",
        .spanish: "es",
        .portuguese: "pt",
        .italian: "it",
        .german: "de",
        .russian: "ru",
        .arabic: "ar",
        .thai: "th",
        .dutch: "nl",
        .indonesian: "id",
        .vietnamese: "vi",
    ]
}

// MARK: - YoudaoDictionaryConfigurationView

/// Toggles for the Collins and example sentence sections of Youdao word results.
private struct YoudaoDictionaryConfigurationView: View {
    // MARK: Internal

    var body: some View {
        Section {
            Toggle("service.configuration.youdao.show_collins.title", isOn: $showCollins)
            Toggle("service.configuration.youdao.show_examples.title", isOn: $showExampleSentences)
        } header: {
            Text("service.youdao.name")
        } footer: {
            Text("service.configuration.youdao.sections.footer")
        }
    }

    // MARK: Private

    @Default(.youdaoShowCollins) private var showCollins
    @Default(.youdaoShowExampleSentences) private var showExampleSentences
}
