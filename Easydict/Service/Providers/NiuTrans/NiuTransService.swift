//
//  NiuTransService.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Alamofire
import Defaults
import Foundation
import SwiftUI

private let kNiuTransURL = "https://niutrans.com"
private let kNiuTransAPIURL = "https://api.niutrans.com/NiuTransServer/translation"

// MARK: - NiuTransService

class NiuTransService: QueryService {
    // MARK: Open

    /// Returns configuration items for the NiuTrans service settings view.
    open override func configurationListItems() -> Any? {
        ServiceCredentialsSection(service: self, observeKeys: [.niuTransAPIKey]) {
            SecureInputCell(
                textFieldTitleKey: "service.configuration.niutrans.api_key.title",
                key: .niuTransAPIKey
            )
        }
    }

    // MARK: Internal

    // MARK: - Supported Languages

    /// Niutrans translate supported languages: https://niutrans.com/documents/contents/trans_text#languageList
    override var languageCodes: [TranslationLanguage: String] { Self.providerCodes }

    // MARK: - Service Type & Configuration

    override func serviceType() -> ServiceType {
        .niuTrans
    }

    override func name() -> String {
        NSLocalizedString("service.niutrans.name", comment: "")
    }

    override func link() -> String {
        kNiuTransURL
    }

    // MARK: - API Key

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .builtIn
    }

    override func totalFreeQueryCharacterCount() -> Int {
        1000 * 10000
    }

    // MARK: - Translate

    override func truncatesTranslationInput(_ text: String, from _: TranslationLanguage) -> Bool {
        (text as NSString).length > 5000
    }

    /// Translate text using NiuTrans API.
    override func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        try await withCheckedThrowingContinuation { continuation in
            niuTransTranslate(text, from: from, to: to) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    // MARK: Private

    private static let providerCodes: [TranslationLanguage: String] = [
        .auto: "auto",
        .simplifiedChinese: "zh",
        .traditionalChinese: "cht",
        .english: "en",
        .japanese: "ja",
        .korean: "ko",
        .french: "fr",
        .spanish: "es",
        .catalan: "ca",
        .portuguese: "pt",
        .brazilianPortuguese: "pt-BR",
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
        .norwegian: "no",
        .serbian: "sr",
        .croatian: "hr",
        .mongolian: "mn",
        .hebrew: "he",
        .georgian: "jy",
    ]

    // MARK: - Private Properties

    private var apiKey: String {
        let key = Defaults[.niuTransAPIKey]
        if key.isEmpty {
            return niutransAPIKey
        }
        return key
    }
}

// MARK: - NiuTransService + Translate

extension NiuTransService {
    // MARK: - NiuTrans API

    private func niuTransTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        completion: @escaping (QueryResult, (any Error)?) -> ()
    ) {
        let sourceLangCode = languageCode(forLanguage: from) ?? "auto"
        let targetLangCode = languageCode(forLanguage: to) ?? ""

        let params: [String: Any] = [
            "apikey": apiKey,
            "src_text": text.truncated(5000),
            "from": sourceLangCode,
            "to": targetLangCode,
            "source": "Easydict",
        ]

        let request = AF.request(
            kNiuTransAPIURL,
            method: .post,
            parameters: params,
            encoding: URLEncoding.httpBody,
            requestModifier: { request in
                request.timeoutInterval = AppConstants.networkTimeoutInterval
            }
        )
        .validate(statusCode: 200 ..< 300)

        request.responseData { [weak self] response in
            guard let self = self else {
                completion(QueryResult(), CancellationError())
                return
            }

            if queryModel.isServiceStopped(serviceType().rawValue) {
                completion(result, CancellationError())
                return
            }

            if let error = response.error {
                if (error as NSError).code == NSURLErrorCancelled {
                    completion(result, CancellationError())
                    return
                }

                logError("NiuTransTranslate error: \(error)")
                completion(result, error)
                return
            }

            guard let responseData = response.data else {
                completion(result, QueryError(type: .api, message: "Invalid response"))
                return
            }

            parseResponse(responseData, completion: completion)
        }

        queryModel.setStop({
            request.cancel()
        }, serviceType: serviceType().rawValue)
    }

    // MARK: - Response Parser

    private func parseResponse(
        _ responseData: Data,
        completion: @escaping (QueryResult, (any Error)?) -> ()
    ) {
        do {
            guard let responseDict = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                completion(result, QueryError(type: .api, message: "Invalid response"))
                return
            }

            let response = try JSONDecoder().decode(NiuTransTranslateResponse.self, from: responseData)

            if let translatedText = response.tgtText?.trimmingCharacters(in: .newlines),
               !translatedText.isEmpty {
                result.translatedResults = translatedText.toParagraphs()
                result.raw = responseDict as NSDictionary
                completion(result, nil)
            } else if let errorCode = response.errorCode {
                var message = errorCode
                if let errorMsg = response.errorMsg {
                    message = "\(errorCode), \(errorMsg)"
                }
                completion(result, QueryError(type: .api, message: message))
            } else {
                completion(result, QueryError(type: .api, message: "Unknown error"))
            }
        } catch {
            completion(result, QueryError(type: .api, message: "Failed to decode response"))
        }
    }
}

// MARK: - NiuTransTranslateResponse

/// NiuTrans Translate Response
///
/// Docs: https://niutrans.com/documents/contents/trans_text#languageList
///
/// Success response:
/// ```json
/// {
///     "from": "zh",
///     "to": "en",
///     "tgt_text": "Hello"
/// }
/// ```
///
/// Failure response:
/// ```json
/// {
///     "apikey": "",
///     "error_code": "13002",
///     "error_msg": "apikey is empty",
///     "from": "en",
///     "src_text": "good",
///     "to": "zh"
/// }
/// ```
struct NiuTransTranslateResponse: Codable {
    enum CodingKeys: String, CodingKey {
        case from
        case to
        case tgtText = "tgt_text"
        case srcText = "src_text"
        case errorMsg = "error_msg"
        case errorCode = "error_code"
        case apikey
    }

    let from: String?
    let to: String?
    let tgtText: String?
    let srcText: String?
    let errorMsg: String?
    let errorCode: String?
    let apikey: String?
}
