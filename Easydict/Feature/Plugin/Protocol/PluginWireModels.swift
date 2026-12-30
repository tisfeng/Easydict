//
//  PluginWireModels.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginErrorCode

enum PluginErrorCode: Int, Sendable {
    case invalidRequest = 1001
    case scriptError = 1002
    case invalidResult = 1003
    case timeout = 1004
    case cancelled = 1005
    case httpBlocked = 1006
    case httpFailed = 1007
    case responseTooLarge = 1008
    case cryptoError = 1009
    case runnerCrashed = 1010
    case unauthorized = 1011
    case storageQuotaExceeded = 1012
    case collateralRunnerRestart = 1013
}

// MARK: - PluginError

struct PluginError: Error, LocalizedError, Equatable, Sendable {
    // MARK: Lifecycle

    init(code: PluginErrorCode, message: String) {
        self.code = code
        self.message = message
    }

    init(nsError: NSError) {
        if nsError.domain == PluginXPCConstants.errorDomain,
           let parsedCode = PluginErrorCode(rawValue: nsError.code) {
            self.code = parsedCode
            self.message = nsError.localizedDescription
        } else {
            self.code = .runnerCrashed
            self.message = nsError.localizedDescription
        }
    }

    // MARK: Internal

    let code: PluginErrorCode
    let message: String

    var errorDescription: String? { message }

    var asNSError: NSError {
        NSError(
            domain: PluginXPCConstants.errorDomain,
            code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

// MARK: - PluginOptionValue

/// JSON-compatible scalar value shared across manifest defaults, `options.json`, and `easydict.options`.
enum PluginOptionValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)

    // MARK: Lifecycle

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Check Bool before Double so JSON booleans are not coerced to 0/1.
        if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.typeMismatch(
                PluginOptionValue.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected string, number, or boolean for PluginOptionValue."
                )
            )
        }
    }

    // MARK: Internal

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case let .number(value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        }
    }
}

// MARK: - PluginRuntimeEnv

/// Read-only `easydict.env` metadata exposed to JavaScript plugins.
struct PluginRuntimeEnv: Codable, Equatable, Sendable {
    var appVersion = "0.0.0"
    var pluginId: String
    var pluginVersion = "1.0.0"
    var apiVersion = 1
    var locale = "en"
    var platform = "macos"
}

// MARK: - PluginQueryContext

struct PluginQueryContext: Codable, Equatable, Sendable {
    var isWord: Bool?
    var appLocale: String?
}

// MARK: - PluginTranslateQuery

struct PluginTranslateQuery: Codable, Equatable, Sendable {
    var text: String
    var from: String
    var to: String
    var context: PluginQueryContext?
}

// MARK: - PluginExecutionKind

enum PluginExecutionKind: String, Codable, Equatable, Sendable {
    case translate
    case action
}

// MARK: - PluginActionResultSnapshot

struct PluginActionResultSnapshot: Codable, Equatable, Sendable {
    // MARK: Lifecycle

    init(
        text: String,
        detectedLanguage: String? = nil,
        serviceType: String? = nil,
        serviceId: String? = nil,
        serviceName: String? = nil
    ) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.serviceType = serviceType
        self.serviceId = serviceId ?? serviceType
        self.serviceName = serviceName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decode(String.self, forKey: .text)
        self.detectedLanguage = try container.decodeIfPresent(String.self, forKey: .detectedLanguage)
        self.serviceType = try container.decodeIfPresent(String.self, forKey: .serviceType)
        self.serviceId = try container.decodeIfPresent(String.self, forKey: .serviceId) ?? serviceType
        self.serviceName = try container.decodeIfPresent(String.self, forKey: .serviceName)
    }

    // MARK: Internal

    let text: String
    let detectedLanguage: String?
    let serviceType: String?
    let serviceId: String?
    let serviceName: String?
}

// MARK: - PluginActionContext

struct PluginActionContext: Codable, Equatable, Sendable {
    // MARK: Lifecycle

    init(
        actionId: String? = nil,
        surface: String = "query-result",
        query: PluginTranslateQuery,
        result: PluginActionResultSnapshot? = nil,
        queryType: String? = nil,
        appLocale: String? = nil
    ) {
        self.actionId = actionId
        self.surface = surface
        self.text = query.text
        self.from = query.from
        self.to = query.to
        self.query = query
        self.result = result
        self.queryType = queryType
        self.appLocale = appLocale ?? query.context?.appLocale
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedQuery = try container.decode(PluginTranslateQuery.self, forKey: .query)
        self.query = decodedQuery
        self.actionId = try container.decodeIfPresent(String.self, forKey: .actionId)
        self.surface = try container.decodeIfPresent(String.self, forKey: .surface) ?? "query-result"
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? decodedQuery.text
        self.from = try container.decodeIfPresent(String.self, forKey: .from) ?? decodedQuery.from
        self.to = try container.decodeIfPresent(String.self, forKey: .to) ?? decodedQuery.to
        self.result = try container.decodeIfPresent(PluginActionResultSnapshot.self, forKey: .result)
        self.queryType = try container.decodeIfPresent(String.self, forKey: .queryType)
        self.appLocale = try container.decodeIfPresent(String.self, forKey: .appLocale)
            ?? decodedQuery.context?.appLocale
    }

    // MARK: Internal

    let actionId: String?
    let surface: String
    let text: String
    let from: String?
    let to: String?
    let query: PluginTranslateQuery
    let result: PluginActionResultSnapshot?
    let queryType: String?
    let appLocale: String?

    var hasResult: Bool {
        guard let result else { return false }
        return !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - PluginActionExecutionResult

struct PluginActionExecutionResult: Codable, Equatable, Sendable {
    var ok = true
    var message: String?
}

// MARK: - PluginStreamChunk

struct PluginStreamChunk: Codable, Equatable, Sendable {
    var delta: String?
    var text: String?
    var detectedLanguage: String?
    var isFinished: Bool?
}

// MARK: - PluginExecutionRequest

struct PluginExecutionRequest: Codable, Equatable, Sendable {
    var requestID = UUID().uuidString
    var pluginID: String
    var script: String
    var functionName = "translate"
    var executionKind: PluginExecutionKind = .translate
    var query: PluginTranslateQuery
    var actionContext: PluginActionContext?
    var timeoutSeconds: TimeInterval = PluginXPCConstants.defaultTimeoutSeconds
    var env: PluginRuntimeEnv?
    var options: [String: PluginOptionValue]?
    var allowDirectSecretRead = false
    var allowedSigningAlgorithms: [String]?
}

// MARK: - PluginTranslateResult

struct PluginTranslateResult: Codable, Equatable, Sendable {
    var text: String
    var detectedLanguage: String?
    var dictionary: PluginDictionaryResult?
}

// MARK: - PluginDictionaryResult

struct PluginDictionaryResult: Codable, Equatable, Sendable {
    var word: String?
    var phonetics: [PluginWordPhonetic]?
    var definitions: [PluginWordDefinition]?
    var forms: [PluginWordForm]?
    var examples: [PluginWordExample]?
    var synonyms: [String]?
    var antonyms: [String]?
    var tags: [String]?
    var etymology: String?
}

// MARK: - PluginWordPhonetic

struct PluginWordPhonetic: Codable, Equatable, Sendable {
    var text: String?
    var word: String?
    var language: String?
    var audioUrl: String?
    var accent: String?
}

// MARK: - PluginWordDefinition

struct PluginWordDefinition: Codable, Equatable, Sendable {
    var partOfSpeech: String?
    var meanings: [String]
    var examples: [String]?
}

// MARK: - PluginWordForm

struct PluginWordForm: Codable, Equatable, Sendable {
    var name: String
    var value: String
}

// MARK: - PluginWordExample

struct PluginWordExample: Codable, Equatable, Sendable {
    var source: String
    var target: String?
}

// MARK: - PluginFetchAuth

/// Host-side credential injection directive passed in `fetch(url, { auth })`.
struct PluginFetchAuth: Codable, Equatable, Sendable {
    var type: String
    var secret: String
    var name: String?
    var prefix: String?
}

// MARK: - PluginHTTPRequest

struct PluginHTTPRequest: Codable, Equatable, Sendable {
    var requestID = UUID().uuidString
    var pluginID: String
    var url: String
    var method = "GET"
    var headers: [String: String] = [:]
    var bodyBase64: String?
    var timeoutSeconds: TimeInterval?
    var credentialID: String?
    var auth: PluginFetchAuth?
}

// MARK: - PluginHTTPResponse

struct PluginHTTPResponse: Codable, Equatable, Sendable {
    var status: Int
    var statusText: String
    var url: String
    var headers: [String: String]
    var bodyBase64: String
}

// MARK: - PluginHashInputPart

/// Structured input part for `easydict.crypto` operations so secret values are resolved
/// exclusively on the host without crossing into JavaScript.
enum PluginHashInputPart: Codable, Equatable, Sendable {
    case text(String)
    case secretRef(String)

    // MARK: Lifecycle

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        let value = try container.decode(String.self, forKey: .value)
        switch type {
        case "text": self = .text(value)
        case "secretRef": self = .secretRef(value)
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Invalid part")
        }
    }

    // MARK: Internal

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(val):
            try container.encode("text", forKey: .type)
            try container.encode(val, forKey: .value)
        case let .secretRef(key):
            try container.encode("secretRef", forKey: .type)
            try container.encode(key, forKey: .value)
        }
    }

    // MARK: Private

    private enum CodingKeys: String, CodingKey { case type, value }
}

// MARK: - PluginCryptoRequest

struct PluginCryptoRequest: Codable, Equatable, Sendable {
    var pluginID: String
    var algorithm: String
    var dataBase64 = ""
    var inputParts: [PluginHashInputPart]?
    var keyCredentialID: String?
    var keyUTF8: String?
    var outputEncoding = "hex"

    var usesSecret: Bool {
        keyCredentialID != nil ||
            (inputParts?.contains { if case .secretRef = $0 { return true }; return false } ?? false)
    }
}

// MARK: - PluginCryptoResponse

struct PluginCryptoResponse: Codable, Equatable, Sendable {
    var digest: String
}

// MARK: - PluginHTTPStreamMetadata

struct PluginHTTPStreamMetadata: Codable, Equatable, Sendable {
    var status: Int
    var statusText: String
    var url: String
    var headers: [String: String]
}

// MARK: - PluginStorageOperation

enum PluginStorageOperation: String, Codable, Equatable, Sendable {
    case get, set, remove, keys, clear
}

// MARK: - PluginStorageRequest

struct PluginStorageRequest: Codable, Equatable, Sendable {
    var pluginID: String
    var operation: PluginStorageOperation
    var key: String?
    var jsonValue: String?
}

// MARK: - PluginStorageResponse

struct PluginStorageResponse: Codable, Equatable, Sendable {
    var jsonValue: String?
    var keys: [String]?
}

// MARK: - PluginCapabilityKind

enum PluginCapabilityKind: String, Codable, Equatable, Sendable {
    case uiShowToast
    case uiShowText
    case uiQuery
    case clipboardWriteText
    case servicesTranslate
    case servicesDetectLanguage
    case servicesSpeak
    case vocabularyAdd
}

// MARK: - PluginCapabilityRequest

struct PluginCapabilityRequest: Codable, Equatable, Sendable {
    var requestID: String
    var pluginID: String
    var kind: PluginCapabilityKind
    var payloadJSON: String
}

// MARK: - PluginCapabilityResponse

struct PluginCapabilityResponse: Codable, Equatable, Sendable {
    var payloadJSON = "{}"
}
