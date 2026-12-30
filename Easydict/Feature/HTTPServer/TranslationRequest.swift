//
//  TranslationRequest.swift
//  Easydict
//
//  Created by tisfeng on 2024/8/3.
//  Copyright © 2024 izual. All rights reserved.
//

import Vapor

// MARK: - TranslationRequest

struct TranslationRequest: Content {
    // MARK: Lifecycle

    // Custom initializer for default values
    init(
        text: String,
        sourceLanguage: String? = nil,
        targetLanguage: String,
        serviceType: String,
        appleDictionaryNames: [String]? = nil,
        queryType: QueryTextType = [],
        recordVocabulary: Bool = true,
        context: String? = nil
    ) {
        self.text = text
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.serviceType = serviceType
        self.appleDictionaryNames = appleDictionaryNames
        self.queryType = queryType
        self.recordVocabulary = recordVocabulary
        self.context = context
    }

    /// Preserve the defaults for clients that omit optional request fields.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            text: container.decode(String.self, forKey: .text),
            sourceLanguage: container.decodeIfPresent(String.self, forKey: .sourceLanguage),
            targetLanguage: container.decode(String.self, forKey: .targetLanguage),
            serviceType: container.decode(String.self, forKey: .serviceType),
            appleDictionaryNames: container.decodeIfPresent([String].self, forKey: .appleDictionaryNames),
            queryType: container.decodeIfPresent(QueryTextType.self, forKey: .queryType) ?? [],
            recordVocabulary: container.decodeIfPresent(Bool.self, forKey: .recordVocabulary) ?? true,
            context: container.decodeIfPresent(String.self, forKey: .context)
        )
    }

    // MARK: Internal

    var text: String
    var sourceLanguage: String? // BCP-47 language code. If sourceLanguage is nil, it will be auto detected.
    var targetLanguage: String
    var serviceType: String
    var appleDictionaryNames: [String]?
    var queryType: QueryTextType // [] means auto detect query type.

    /// False skips the notebook for this request. True still respects the user's settings.
    var recordVocabulary: Bool

    /// Background for disambiguating the source text in AI translation prompts.
    var context: String?
}

// MARK: - TranslationResponse

struct TranslationResponse: Content {
    var translatedText: String
    var sourceLanguage: String
    var HTMLStrings: [String]?
    var dictionaryEntry: DictionaryEntry?
}

// MARK: - OCRRequest

struct OCRRequest: Content {
    var imageData: Data
    var sourceLanguage: String?
}

// MARK: - OCRResponse

struct OCRResponse: Content {
    var ocrText: String
    var sourceLanguage: String
}

// MARK: - DetectRequest

struct DetectRequest: Content {
    var text: String
}

// MARK: - DetectResponse

struct DetectResponse: Content {
    var sourceLanguage: String // BCP-47 language code
}

// MARK: - GetSelectedTextResponse

struct GetSelectedTextResponse: Content {
    var selectedText: String?
}

// MARK: - QueryTextType + Codable

extension QueryTextType: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(UInt.self)
        self.init(rawValue: rawValue)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - HTTPTranslationExample

/// Build only from the local listener and the public ID. Never serialize service configuration.
struct HTTPTranslationExample {
    let address: String
    let serviceID: String
    let isStream: Bool

    var url: String { address + "/translate" }

    var json: String {
        let type = ServiceType(rawValue: serviceID)
        let isDictionary = type == .appleDictionary || type == .mDict
        let request = TranslationRequest(
            text: isDictionary ? "orchard" : "They have long trunks.",
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            serviceType: serviceID,
            queryType: isDictionary ? .dictionary : .translation,
            recordVocabulary: false,
            context: isStream ? "We are watching elephants." : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(request) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    func curl(stream: Bool) -> String {
        let endpoint = stream ? address + "/streamTranslate" : url
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "curl \(stream ? "-N " : "")-sS \(quote(endpoint)) -H 'Content-Type: application/json' --data-raw \(quote(json))"
    }
}
