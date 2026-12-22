//
//  CLIProtocol.swift
//  Easydict
//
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
    case ocr
    case detect
    case selectedText = "selected_text"
    case query
    case action
    case services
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
    var ocr: CLIOCRPayload?
    var detect: CLIDetectPayload?
    var query: CLIQueryPayload?
    var action: CLIActionPayload?
    var services: CLIServicesPayload?
}

// MARK: - CLITranslatePayload

struct CLITranslatePayload: Codable, Sendable {
    var text: String
    var sourceLanguage: String?
    var targetLanguage: String?
    var serviceType: String?
    var appleDictionaryNames: [String]?
    var queryMode: CLIQueryMode?
    var stream: Bool
    var recordVocabulary: Bool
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
}

// MARK: - CLIDetectPayload

struct CLIDetectPayload: Codable, Sendable {
    var text: String
}

// MARK: - CLIQueryPayload

struct CLIQueryPayload: Codable, Sendable {
    var text: String?
    var imagePath: String?
    var window: CLIWindowTarget?
    var autoQuery: Bool?
}

// MARK: - CLIActionPayload

struct CLIActionPayload: Codable, Sendable {
    var name: String
}

// MARK: - CLIServicesPayload

struct CLIServicesPayload: Codable, Sendable {
    var enabledOnly: Bool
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
    var ocr: CLIOCRResult?
    var detect: CLIDetectResult?
    var selectedText: CLISelectedTextResult?
    var services: [CLIServiceInfo]?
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
    var htmlStrings: [String]?
    var dictionaryEntry: CLIJSONValue?
}

// MARK: - CLIOCRResult

struct CLIOCRResult: Codable, Sendable {
    var ocrText: String
    var sourceLanguage: String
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
