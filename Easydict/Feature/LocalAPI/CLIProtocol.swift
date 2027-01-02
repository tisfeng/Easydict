//
//  CLIProtocol.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/25.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLIProtocol

/// Wire protocol constants and NDJSON request/response models shared between the
/// Easydict app (`CLIServer`) and the lightweight `easydict` CLI executable.
enum CLIProtocol {
    static let version = 1
    static let maxRequestLineBytes = 20 * 1024 * 1024
}

// MARK: - CLICommand

enum CLICommand: String, Codable, Sendable {
    case translate
    case polish
    case summary
    case explain
    case ocr
    case detect
    case selectedText = "selected_text"
    case speak
    case query
    case action
    case services
    case languages
    case records
    case anki
    case status
    case cancel
}

// MARK: - CLIErrorCode

enum CLIErrorCode: String, Codable, Sendable {
    case invalidRequest = "invalid_request"
    case unsupportedService = "unsupported_service"
    case invalidInput = "invalid_input"
    case serviceError = "service_error"
    case cancelled
    case appUnavailable = "app_unavailable"
    case internalError = "internal_error"
}

// MARK: - CLIWindowTarget

enum CLIWindowTarget: String, Codable, CaseIterable, Sendable {
    case fixed
    case mini
    case main
}

// MARK: - CLIQueryMode

enum CLIQueryMode: String, Codable, CaseIterable, Sendable {
    case auto
    case translate
    case dictionary
    case sentence
}

// MARK: - CLIRequest

struct CLIRequest: Codable, Sendable {
    var version: Int = CLIProtocol.version
    var cmd: CLICommand
    var translate: CLITranslatePayload?
    var aiTool: CLIAIToolPayload?
    var ocr: CLIOCRPayload?
    var detect: CLIDetectPayload?
    var speak: CLISpeakPayload?
    var query: CLIQueryPayload?
    var action: CLIActionPayload?
    var services: CLIServicesPayload?
    var records: CLIRecordsPayload?
    var anki: CLIAnkiPayload?
}

// MARK: - CLITranslatePayload

struct CLITranslatePayload: Codable, Sendable {
    var text: String
    var sourceLanguage: String?
    var targetLanguage: String?
    var serviceTypes: [String] = []
    var allEnabledServices = false
    var window: CLIWindowTarget?
    var appleDictionaryNames: [String]?
    var queryMode: CLIQueryMode?
    var stream: Bool
    var recordVocabulary: Bool
    var addToFavorites = false
    var addToAnki = false

    var isBatch: Bool { allEnabledServices || serviceTypes.count > 1 }
}

// MARK: - CLIAIToolPayload

struct CLIAIToolPayload: Codable, Sendable {
    var text: String
    var sourceLanguage: String?
    var serviceType: String?
    var stream: Bool
}

// MARK: - CLIOCRPayload

struct CLIOCRPayload: Codable, Sendable {
    enum Source: String, Codable, Sendable {
        case file
        case data
        case clipboard
        case screenshot
    }

    var source: Source
    var imagePath: String?
    var imageDataBase64: String?
    var sourceLanguage: String?
    var engine: String?
    var translate: Bool
    var targetLanguage: String?
    var serviceType: String?
}

// MARK: - CLIDetectPayload

struct CLIDetectPayload: Codable, Sendable {
    var text: String
}

// MARK: - CLISpeakPayload

struct CLISpeakPayload: Codable, Sendable {
    static let miliService = "mili-tts"
    static let rateRange = 0.6 ... 1.6

    var text: String
    var language: String?
    var serviceType: String?
    var accent: String?
    var rate: Double?
    var voice: String?
    var wait: Bool
}

// MARK: - CLIQueryPayload

struct CLIQueryPayload: Codable, Sendable {
    var text: String?
    var imagePath: String?
    var window: CLIWindowTarget?
    var autoQuery: Bool?
    var sourceLanguage: String?
    var targetLanguage: String?
}

// MARK: - CLIActionPayload

struct CLIActionPayload: Codable, Sendable {
    var name: String
}

// MARK: - CLIServicesPayload

struct CLIServicesPayload: Codable, Sendable {
    var enabledOnly: Bool
    var window: CLIWindowTarget?
    var ocrOnly: Bool?
    var ttsOnly: Bool?
}

// MARK: - CLIRecordCategory

enum CLIRecordCategory: String, Codable, CaseIterable, Sendable {
    case history
    case favorites
}

// MARK: - CLIRecordsOperation

enum CLIRecordsOperation: String, Codable, Sendable {
    case list
    case add
    case remove
    case clear
    case exportCSV = "export_csv"
}

// MARK: - CLIRecordsPayload

struct CLIRecordsPayload: Codable, Sendable {
    var category: CLIRecordCategory
    var operation: CLIRecordsOperation
    var search: String?
    var limit: Int?
    var text: String?
    var fromLanguage: String?
    var toLanguage: String?
    var translatedResult: String?
    var id: String?
}

// MARK: - CLIAnkiPayload

struct CLIAnkiPayload: Codable, Sendable {
    var text: String
    var sourceLanguage: String?
    var targetLanguage: String?
    var serviceType: String?
}

// MARK: - CLIResponseFrame

struct CLIResponseFrame: Codable, Sendable {
    enum FrameType: String, Codable, Sendable {
        case chunk
        case result
        case error
    }

    var type: FrameType
    var content: String?
    var translate: CLITranslateResult?
    var translateBatch: [CLITranslateItem]?
    var aiTool: CLIAIToolResult?
    var ocr: CLIOCRResult?
    var detect: CLIDetectResult?
    var selectedText: CLISelectedTextResult?
    var services: [CLIServiceInfo]?
    var languages: [CLILanguageInfo]?
    var records: CLIRecordsResult?
    var anki: CLIAnkiResult?
    var status: CLIStatusInfo?
    var action: CLIActionResult?
    var error: CLIErrorPayload?

    static func chunk(_ content: String) -> Self {
        Self(type: .chunk, content: content)
    }

    static func error(code: CLIErrorCode, message: String) -> Self {
        Self(type: .error, error: CLIErrorPayload(code: code, message: message))
    }
}

// MARK: - CLIErrorPayload

struct CLIErrorPayload: Codable, Sendable {
    var code: CLIErrorCode
    var message: String
}

// MARK: - CLITranslateResult

struct CLITranslateResult: Codable, Sendable {
    var translatedText: String
    var sourceLanguage: String
    var targetLanguage: String
    var serviceType: String
    var serviceName: String?
    var htmlStrings: [String]?
    var dictionaryEntry: CLIJSONValue?
    var favoriteResult: CLIActionResult?
    var ankiResult: CLIActionResult?
}

// MARK: - CLITranslateItem

struct CLITranslateItem: Codable, Sendable {
    var serviceType: String
    var serviceName: String
    var translatedText: String?
    var sourceLanguage: String
    var targetLanguage: String
    var htmlStrings: [String]?
    var dictionaryEntry: CLIJSONValue?
    var error: String?
}

// MARK: - CLIAIToolResult

struct CLIAIToolResult: Codable, Sendable {
    var text: String
    var sourceLanguage: String
    var serviceType: String
    var serviceName: String?
}

// MARK: - CLIOCRResult

struct CLIOCRResult: Codable, Sendable {
    var ocrText: String
    var sourceLanguage: String
    var engine: String?
    var translatedText: String?
    var targetLanguage: String?
    var serviceType: String?
}

// MARK: - CLIRecordItem

struct CLIRecordItem: Codable, Sendable {
    var id: String
    var queryText: String
    var fromLanguage: String
    var toLanguage: String
    var translatedResult: String?
    var timestamp: String
}

// MARK: - CLIRecordsResult

struct CLIRecordsResult: Codable, Sendable {
    var category: CLIRecordCategory
    var records: [CLIRecordItem]?
    var csv: String?
    var action: CLIActionResult?
}

// MARK: - CLIAnkiResult

struct CLIAnkiResult: Codable, Sendable {
    var ok: Bool
    var message: String
    var serviceType: String
    var translatedText: String?
}

// MARK: - CLIDetectResult

struct CLIDetectResult: Codable, Sendable {
    var sourceLanguage: String
}

// MARK: - CLISelectedTextResult

struct CLISelectedTextResult: Codable, Sendable {
    var selectedText: String?
}

// MARK: - CLIServiceInfo

struct CLIServiceInfo: Codable, Sendable {
    var id: String
    var serviceType: String
    var uuid: String
    var name: String
    var isStream: Bool
    var allowsMultipleInstances: Bool
    var enabled: Bool
    var supportsOCR: Bool?
    var supportsTTS: Bool?
}

// MARK: - CLILanguageInfo

struct CLILanguageInfo: Codable, Sendable {
    var code: String
    var id: String
    var name: String
    var englishName: String
}

// MARK: - CLIStatusInfo

struct CLIStatusInfo: Codable, Sendable {
    var bundleIdentifier: String
    var version: String
    var build: String
    var socketPath: String
    var httpServerEnabled: Bool
    var httpPort: Int
}

// MARK: - CLIActionResult

struct CLIActionResult: Codable, Sendable {
    var ok: Bool
    var message: String?
}

// MARK: - CLIJSONValue

/// Generic JSON value used to transport structured app models (such as `DictionaryEntry`)
/// without coupling the lightweight CLI target to main-app model types.
enum CLIJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: CLIJSONValue])
    case array([CLIJSONValue])
    case null

    // MARK: Lifecycle

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let numberValue = try? container.decode(Double.self) {
            self = .number(numberValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([CLIJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: CLIJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    // MARK: Internal

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .number(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }
}
