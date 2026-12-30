//
//  PluginHostCapabilities.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - PluginHostCapabilityHooks

/// Optional callbacks and injectable handlers for host capabilities.
/// Production defaults bridge directly to Easydict's `NotificationCenter`, `NSPasteboard`,
/// `QueryServiceFactory` (built-in services only), `AppleService`, `PronunciationPlayer`,
/// and `VocabularyNotebookService`. Tests can inject lightweight closures to avoid side effects.
struct PluginHostCapabilityHooks: Sendable {
    var notificationCenter: NotificationCenter = .default
    var maxServiceCallsPerInvocation = 5
    var onShowToast: (@Sendable (String, String) -> ())?
    var onShowText: (@Sendable (String, String?, String) -> ())?
    var onTriggerQuery: (@Sendable (String, String, String?, String?) -> ())?
    var clipboardWriter: (@Sendable (String) -> ())?
    var serviceTranslator: (@Sendable (String, String, String, String) async throws -> (String, String?))?
    var languageDetector: (@Sendable (String) async throws -> String)?
    var speaker: (@Sendable (String, String) async throws -> ())?
    var vocabularyAdder: (@Sendable (PluginVocabularyAddPayload) throws -> ())?
}

// MARK: - PluginVocabularyAddPayload

struct PluginVocabularyAddPayload: Codable, Equatable, Sendable {
    var text: String
    var translation: String
    var phonetic: String?
    var note: String?
    var from: String?
    var to: String?
}

// MARK: - PluginHostCapabilities

/// Executes permission-checked Phase 2 & Phase 3 host capabilities on behalf of sandboxed plugins.
final class PluginHostCapabilities: @unchecked Sendable {
    // MARK: Lifecycle

    init(hooks: PluginHostCapabilityHooks = PluginHostCapabilityHooks()) {
        self.hooks = hooks
    }

    // MARK: Internal

    let hooks: PluginHostCapabilityHooks

    /// Releases per-invocation call counters when a plugin request completes or is cancelled.
    func clearInvocationState(requestID: String) {
        lock.withLock {
            _ = serviceCallCounts.removeValue(forKey: requestID)
        }
    }

    func handle(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) async throws
        -> PluginCapabilityResponse {
        switch request.kind {
        case .uiShowToast:
            try handleShowToast(request, permissions: permissions)
        case .uiShowText:
            try handleShowText(request, permissions: permissions)
        case .uiQuery:
            try handleUIQuery(request, permissions: permissions)
        case .clipboardWriteText:
            try handleClipboardWrite(request, permissions: permissions)
        case .servicesTranslate:
            try await handleServicesTranslate(request, permissions: permissions)
        case .servicesDetectLanguage:
            try await handleServicesDetectLanguage(request, permissions: permissions)
        case .servicesSpeak:
            try await handleServicesSpeak(request, permissions: permissions)
        case .vocabularyAdd:
            try handleVocabularyAdd(request, permissions: permissions)
        }
    }

    // MARK: Private

    private struct ShowToastPayload: Codable {
        let message: String
    }

    private struct ShowTextPayload: Codable {
        let title: String?
        let text: String
    }

    private struct UIQueryPayload: Codable {
        let text: String
        let from: String?
        let to: String?
    }

    private struct ClipboardWritePayload: Codable {
        let text: String
    }

    private struct ServicesTranslatePayload: Codable {
        let service: String?
        let text: String
        let from: String?
        let to: String?
    }

    private struct ServicesTranslateResult: Codable {
        let text: String
        let detectedLanguage: String?
    }

    private struct DetectLanguagePayload: Codable {
        let text: String
    }

    private struct DetectLanguageResult: Codable {
        let language: String
    }

    private struct SpeakPayload: Codable {
        let text: String
        let language: String?
    }

    @MainActor private static let sharedPronunciationPlayer = PronunciationPlayer()

    private let lock = NSLock()
    private var serviceCallCounts: [String: Int] = [:]

    private func decodePayload<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        guard let data = json.data(using: .utf8) else {
            throw PluginError(code: .invalidRequest, message: "Capability payload must be valid UTF-8 JSON.")
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw PluginError(code: .invalidRequest, message: "Invalid capability payload: \(error)")
        }
    }

    private func encodeResponse<T: Encodable>(_ value: T) throws -> PluginCapabilityResponse {
        let data = try JSONEncoder().encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw PluginError(code: .invalidResult, message: "Failed to encode capability response.")
        }
        return PluginCapabilityResponse(payloadJSON: json)
    }

    // MARK: - UI & Clipboard

    private func handleShowToast(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) throws
        -> PluginCapabilityResponse {
        guard permissions.allowsUI("toast") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' does not have 'ui: [\"toast\"]' permission."
            )
        }
        let payload = try decodePayload(ShowToastPayload.self, from: request.payloadJSON)
        hooks.onShowToast?(request.pluginID, payload.message)
        hooks.notificationCenter.post(
            name: .pluginShowToast,
            object: nil,
            userInfo: [
                UserInfoKey.pluginID: request.pluginID,
                UserInfoKey.pluginToastMessage: payload.message,
            ]
        )
        return PluginCapabilityResponse()
    }

    private func handleShowText(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) throws
        -> PluginCapabilityResponse {
        guard permissions.allowsUI("text") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' does not have 'ui: [\"text\"]' permission."
            )
        }
        let payload = try decodePayload(ShowTextPayload.self, from: request.payloadJSON)
        hooks.onShowText?(request.pluginID, payload.title, payload.text)
        var userInfo: [String: Any] = [
            UserInfoKey.pluginID: request.pluginID,
            UserInfoKey.pluginTextContent: payload.text,
        ]
        if let title = payload.title {
            userInfo[UserInfoKey.pluginTextTitle] = title
        }
        hooks.notificationCenter.post(
            name: .pluginShowText,
            object: nil,
            userInfo: userInfo
        )
        return PluginCapabilityResponse()
    }

    private func handleUIQuery(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) throws
        -> PluginCapabilityResponse {
        guard permissions.allowsUI("query") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' does not have 'ui: [\"query\"]' permission."
            )
        }
        let payload = try decodePayload(UIQueryPayload.self, from: request.payloadJSON)
        guard !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginError(code: .invalidRequest, message: "ui.query requires non-empty text.")
        }
        hooks.onTriggerQuery?(request.pluginID, payload.text, payload.from, payload.to)
        var userInfo: [String: Any] = [
            UserInfoKey.pluginID: request.pluginID,
            UserInfoKey.pluginQueryText: payload.text,
        ]
        if let from = payload.from {
            userInfo[UserInfoKey.pluginQueryFrom] = from
        }
        if let to = payload.to {
            userInfo[UserInfoKey.pluginQueryTo] = to
        }
        hooks.notificationCenter.post(
            name: .pluginTriggerQuery,
            object: nil,
            userInfo: userInfo
        )
        return PluginCapabilityResponse()
    }

    private func handleClipboardWrite(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) throws
        -> PluginCapabilityResponse {
        guard permissions.allowsClipboard("write") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' does not have 'clipboard: [\"write\"]' permission."
            )
        }
        let payload = try decodePayload(ClipboardWritePayload.self, from: request.payloadJSON)
        if let clipboardWriter = hooks.clipboardWriter {
            clipboardWriter(payload.text)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload.text, forType: .string)
        }
        return PluginCapabilityResponse()
    }

    // MARK: - Controlled Built-In Services

    private func handleServicesTranslate(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) async throws
        -> PluginCapabilityResponse {
        let payload = try decodePayload(ServicesTranslatePayload.self, from: request.payloadJSON)
        let targetServiceID = (payload.service ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetServiceID.isEmpty else {
            throw PluginError(
                code: .invalidRequest,
                message: "services.translate requires a non-empty 'serviceId'."
            )
        }

        // Never allow plugin-to-plugin calls to prevent recursion storms.
        guard !targetServiceID.lowercased().hasPrefix("plugin.") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' cannot invoke plugin service '\(targetServiceID)'."
            )
        }

        guard permissions.allowsService(targetServiceID) else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' is not permitted to call service '\(targetServiceID)'."
            )
        }

        try incrementServiceCallCount(requestID: request.requestID)

        let fromCode = payload.from ?? "auto"
        let toCode = payload.to ?? "en"

        if let serviceTranslator = hooks.serviceTranslator {
            let (translatedText, detected) = try await serviceTranslator(
                targetServiceID,
                payload.text,
                fromCode,
                toCode
            )
            return try encodeResponse(ServicesTranslateResult(text: translatedText, detectedLanguage: detected))
        }

        guard let service = QueryServiceFactory.shared.builtInService(matchingPublicID: targetServiceID) else {
            throw PluginError(
                code: .invalidRequest,
                message: "Built-in service '\(targetServiceID)' is unavailable."
            )
        }
        // Double-check runtime type to guarantee plugins can never be invoked recursively.
        guard !(service is PluginQueryService) else {
            throw PluginError(
                code: .unauthorized,
                message: "Calling another plugin service is forbidden."
            )
        }

        let fromLang = PluginResultMapper.defaultLanguageResolver(fromCode)
        let toLang = PluginResultMapper.defaultLanguageResolver(toCode)
        let queryResult = try await service.translate(payload.text, from: fromLang, to: toLang)
        let translatedText = queryResult.translatedText ?? ""
        let detected = queryResult.from == .auto ? nil : queryResult.from.code
        return try encodeResponse(ServicesTranslateResult(text: translatedText, detectedLanguage: detected))
    }

    private func handleServicesDetectLanguage(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) async throws
        -> PluginCapabilityResponse {
        guard permissions.allowsService("detectLanguage") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' is not permitted to call 'services.detectLanguage'."
            )
        }
        let payload = try decodePayload(DetectLanguagePayload.self, from: request.payloadJSON)
        guard !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginError(code: .invalidRequest, message: "detectLanguage requires non-empty text.")
        }

        if let languageDetector = hooks.languageDetector {
            let code = try await languageDetector(payload.text)
            return try encodeResponse(DetectLanguageResult(language: code))
        }

        let detected = try await AppleService.shared.detectText(payload.text)
        let code = detected == .auto ? "auto" : detected.code
        return try encodeResponse(DetectLanguageResult(language: code))
    }

    private func handleServicesSpeak(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) async throws
        -> PluginCapabilityResponse {
        guard permissions.allowsService("speak") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' is not permitted to call 'services.speak'."
            )
        }
        let payload = try decodePayload(SpeakPayload.self, from: request.payloadJSON)
        guard !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginError(code: .invalidRequest, message: "speak requires non-empty text.")
        }
        let langCode = payload.language ?? "en"

        if let speaker = hooks.speaker {
            try await speaker(payload.text, langCode)
            return PluginCapabilityResponse()
        }

        let language = PluginResultMapper.defaultLanguageResolver(langCode)
        await MainActor.run {
            let player = Self.sharedPronunciationPlayer
            player.play(payload.text, language: language, accent: nil, audioURL: nil, service: nil)
        }
        return PluginCapabilityResponse()
    }

    // MARK: - Vocabulary

    private func handleVocabularyAdd(
        _ request: PluginCapabilityRequest,
        permissions: PluginPermissions
    ) throws
        -> PluginCapabilityResponse {
        guard permissions.allowsVocabulary("add") else {
            throw PluginError(
                code: .unauthorized,
                message: "Plugin '\(request.pluginID)' does not have 'vocabulary: [\"add\"]' permission."
            )
        }
        let payload = try decodePayload(PluginVocabularyAddPayload.self, from: request.payloadJSON)
        guard !payload.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PluginError(code: .invalidRequest, message: "vocabulary.add requires non-empty text.")
        }

        if let vocabularyAdder = hooks.vocabularyAdder {
            try vocabularyAdder(payload)
            return PluginCapabilityResponse()
        }

        let sourceLang = payload.from ?? "auto"
        let targetLang = payload.to ?? "en"
        let normalizedPhonetic = PluginResultMapper.normalizePhoneticValue(payload.phonetic)
        let phonetics: [WordPhonetic]? = normalizedPhonetic.map { value in
            [
                WordPhonetic(
                    word: payload.text,
                    language: PluginResultMapper.defaultLanguageResolver(sourceLang),
                    value: value
                ),
            ]
        }
        let parts: [WordPart]? = payload.note.flatMap { note in
            note.isEmpty ? nil : [WordPart(part: "note", means: [note])]
        }
        let dictionaryEntry: DictionaryEntry? = (phonetics != nil || parts != nil)
            ? DictionaryEntry(phonetics: phonetics, parts: parts)
            : nil

        let entry = VocabularyEntry(
            text: payload.text,
            sourceLanguage: sourceLang,
            targetLanguage: targetLang,
            translatedText: payload.translation,
            timestamp: Date(),
            dictionaryEntry: dictionaryEntry
        )
        try VocabularyNotebookService.shared.appendEntry(entry)
        return PluginCapabilityResponse()
    }

    private func incrementServiceCallCount(requestID: String) throws {
        try lock.withLock {
            let nextCount = (serviceCallCounts[requestID] ?? 0) + 1
            guard nextCount <= hooks.maxServiceCallsPerInvocation else {
                throw PluginError(
                    code: .unauthorized,
                    message: "Exceeded maximum of \(hooks.maxServiceCallsPerInvocation) host service calls per invocation."
                )
            }
            serviceCallCounts[requestID] = nextCount
        }
    }
}
