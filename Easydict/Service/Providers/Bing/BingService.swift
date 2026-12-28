//
//  BingService.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation
import SwiftUI

// MARK: - BingService

class BingService: QueryService {
    // MARK: Open

    /// Returns configuration items for the Bing service settings view.
    open override func configurationListItems() -> Any? {
        ServiceCredentialsSection(service: self, observeKeys: [.bingCookieKey], requiredKeys: []) {
            SecureInputCell(
                textFieldTitleKey: "service.configuration.bing.cookie.title",
                key: .bingCookieKey
            )
        }
    }

    // MARK: Internal

    // MARK: - Supported Languages

    /// Azure translate supported languages: https://learn.microsoft.com/zh-cn/azure/ai-services/translator/language-support
    override var languageCodes: [TranslationLanguage: String] { Self.providerCodes }

    // MARK: - Internal Properties (for extension)

    lazy var bingClient = BingClient()
    var isDictQueryResult = false

    // MARK: - Service Type & Configuration

    override func serviceType() -> ServiceType {
        .bing
    }

    override func name() -> String {
        NSLocalizedString("service.bing.name", comment: "")
    }

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .none
    }

    // MARK: - Query Text Type

    override func intelligentQueryTextType() -> QueryTextType {
        AppConfiguration.shared.intelligentQueryTextTypeForServiceType(serviceType())
    }

    // MARK: - Word Link

    override func wordLink(_ queryModel: QueryModel) -> String? {
        let textLanguage = queryModel.queryFromLanguage
        let from = languageCode(forLanguage: textLanguage) ?? ""
        let to = languageCode(forLanguage: queryModel.queryTargetLanguage) ?? ""
        let maxText = maxTextLength(queryModel.queryText, fromLanguage: textLanguage)

        var text = maxText

        // If Chinese text too long, web link page will report error.
        if textLanguage.isChinese {
            text = maxText.trimToMaxLength(450)
        }

        if isDictQueryResult {
            let encodedText = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            return "https://\(bingClient.bingConfig.host ?? BingConfig.chinaHost)/dict/search?q=\(encodedText)"
        }

        let encodedText = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
        return "\(bingClient.bingConfig.translatorURLString)/?text=\(encodedText)&from=\(from)&to=\(to)"
    }

    // MARK: - Translate

    /// Translate text using Bing APIs.
    override func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        let generation = updateResultLock.withLock { QueryService.queryGeneration ?? resultGeneration }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                bingTranslate(
                    text,
                    useDictQuery: isEnglishWordToChinese(text, from: from, to: to),
                    from: from,
                    to: to,
                    queryGeneration: generation
                ) { result, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: result)
                    }
                }
            }
        } onCancel: {
            self.updateResultLock.withLock {
                guard self.resultGeneration == generation else { return }
                self.cancelStream()
            }
        }
    }

    override func cancelStream() {
        updateResultLock.withLock {
            resultGeneration &+= 1
            bingClient.cancelActiveRequests()
            result?.isStreamFinished = true
            result?.isLoading = false
        }
    }

    // MARK: - Text to Audio

    /// Generate audio URL using Bing TTS.
    override func textToAudio(
        _ text: String,
        fromLanguage from: TranslationLanguage,
        accent: String?
    ) async throws
        -> String? {
        var language = from
        if from == .classicalChinese {
            language = .simplifiedChinese
        }

        let filePath = WordAudioCache.fileURL(
            text,
            language: language,
            accent: accent,
            serviceType: serviceType()
        ).path

        // If file path already exists.
        if FileManager.default.fileExists(atPath: filePath) {
            return filePath
        }

        logInfo("Bing is fetching text audio")

        let audioData: Data? = try await withCheckedThrowingContinuation { continuation in
            audioRequest.fetchTextToAudio(
                text: text,
                fromLanguage: language,
                accent: accent
            ) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: data)
            }
        }

        guard let audioData else {
            return nil
        }

        try? audioData.write(to: URL(fileURLWithPath: filePath))
        return filePath
    }

    // MARK: - Internal Methods (for extension)

    override func truncatesTranslationInput(_ text: String, from _: TranslationLanguage) -> Bool {
        text.count > 1000
    }

    func maxTextLength(_ text: String, fromLanguage: TranslationLanguage) -> String {
        if text.count > 1000 {
            return String(text.prefix(1000))
        }
        return text
    }

    func isEnglishWordToChinese(_ text: String, from: TranslationLanguage, to: TranslationLanguage) -> Bool {
        if from == .english, to == .simplifiedChinese,
           text.shouldQueryDictionary(withLanguage: from, maxWordCount: 1) {
            return true
        }
        return false
    }

    // MARK: Private

    private static let providerCodes: [TranslationLanguage: String] = [
        .auto: "auto-detect",
        .simplifiedChinese: "zh-Hans",
        .traditionalChinese: "zh-Hant",
        .english: "en",
        .japanese: "ja",
        .korean: "ko",
        .french: "fr",
        .spanish: "es",
        .catalan: "ca",
        .portuguese: "pt-PT",
        .brazilianPortuguese: "pt",
        .italian: "it",
        .german: "de",
        .russian: "ru",
        .arabic: "ar",
        .swedish: "sv",
        .romanian: "ro",
        .thai: "th",
        .slovak: "sk",
        .dutch: "nl",
        .hungarian: "hu",
        .greek: "el",
        .danish: "da",
        .finnish: "fi",
        .polish: "pl",
        .czech: "cs",
        .turkish: "tr",
        .lithuanian: "lt",
        .latvian: "lv",
        .ukrainian: "uk",
        .bulgarian: "bg",
        .indonesian: "id",
        .malay: "ms",
        .slovenian: "sl",
        .estonian: "et",
        .vietnamese: "vi",
        .persian: "fa",
        .hindi: "hi",
        .telugu: "te",
        .tamil: "ta",
        .urdu: "ur",
        .filipino: "fil",
        .khmer: "km",
        .lao: "lo",
        .bengali: "bn",
        .burmese: "my",
        .norwegian: "nb",
        .serbian: "sr-Cyrl",
        .croatian: "hr",
        .mongolian: "mn-Mong",
        .hebrew: "he",
        .georgian: "ka",
        .uyghur: "ug",
    ]

    // Speech and translation must not cancel each other's in-flight requests.
    private lazy var audioRequest = BingClient()
}
