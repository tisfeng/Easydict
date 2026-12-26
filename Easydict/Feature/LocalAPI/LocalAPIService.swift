//
//  LocalAPIService.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import Foundation
import OpenAI
import SelectedTextKit

// MARK: - LocalAPIError

/// Structured error surfaced by `LocalAPIService` to both CLI and HTTP adapters.
struct LocalAPIError: LocalizedError, Sendable {
    let code: CLIErrorCode
    let message: String

    var errorDescription: String? { message }
}

// MARK: - LocalTranslationOutput

struct LocalTranslationOutput {
    let translatedText: String
    let sourceLanguage: TranslationLanguage
    let targetLanguage: TranslationLanguage
    let serviceType: String
    let htmlStrings: [String]?
    let dictionaryEntry: DictionaryEntry?
}

// MARK: - LocalStreamTranslation

struct LocalStreamTranslation {
    let streamService: StreamService
    let chatStream: AsyncThrowingStream<ChatStreamResult, Error>
    let fallbackModel: String
    let sourceLanguage: TranslationLanguage
    let targetLanguage: TranslationLanguage
    let serviceType: String
}

// MARK: - LocalAPIService

/// Protocol-agnostic local service facade shared by the Vapor HTTP server and the native CLI server.
final class LocalAPIService: @unchecked Sendable {
    static let shared = LocalAPIService()

    // MARK: - Translation

    /// Executes a non-streaming translation request for HTTP callers.
    /// Rejects empty or unsupported service types and streaming-only transports before language detection.
    func translate(
        request: TranslationRequest,
        recordVocabulary: Bool,
        allowStreamAggregation: Bool = false
    ) async throws
        -> LocalTranslationOutput {
        let trimmedType = request.serviceType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedType.isEmpty,
              let resolvedType = canonicalServiceTypeID(trimmedType),
              let service = QueryServiceFactory.shared.service(withTypeId: resolvedType)
        else {
            throw QueryError(type: .unsupportedServiceType, message: request.serviceType)
        }

        if let appleDictionary = service as? AppleDictionary, let names = request.appleDictionaryNames {
            appleDictionary.appleDictionaryNames = names
        }

        if let streamService = service as? StreamService, streamService.usesStreamingTransport {
            guard allowStreamAggregation else {
                let message =
                    "\(request.serviceType) is stream service, which does not support 'translate'. Please use 'streamTranslate instead."
                throw QueryError(type: .api, message: message)
            }

            let (resolvedFrom, resolvedTo) = try await resolveLanguages(
                text: request.text,
                sourceLanguage: request.sourceLanguage,
                targetLanguage: request.targetLanguage.isEmpty ? nil : request.targetLanguage
            )
            var resolvedRequest = request
            resolvedRequest.sourceLanguage = resolvedFrom.code
            resolvedRequest.targetLanguage = resolvedTo.code
            resolvedRequest.serviceType = resolvedType

            return try await streamTranslateAggregated(
                streamService: streamService,
                request: resolvedRequest,
                recordVocabulary: recordVocabulary,
                onChunk: { _ in }
            )
        }

        let (resolvedFrom, resolvedTo) = try await resolveLanguages(
            text: request.text,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage.isEmpty ? nil : request.targetLanguage
        )

        var resolvedRequest = request
        resolvedRequest.sourceLanguage = resolvedFrom.code
        resolvedRequest.targetLanguage = resolvedTo.code
        resolvedRequest.serviceType = resolvedType

        let result = try await service.translate(request: resolvedRequest)
        if recordVocabulary {
            recordVocabularyEntry(service: service, result: result)
        }

        return LocalTranslationOutput(
            translatedText: result.translatedText ?? "",
            sourceLanguage: result.from,
            targetLanguage: resolvedTo,
            serviceType: resolvedType,
            htmlStrings: service is AppleDictionary ? result.htmlStrings : nil,
            dictionaryEntry: result.dictionaryEntry
        )
    }

    /// Starts a streaming translation for a `StreamService` (used by Vapor SSE).
    func startStreamTranslate(request: TranslationRequest) async throws -> LocalStreamTranslation {
        let trimmedType = request.serviceType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedType.isEmpty,
              let resolvedType = canonicalServiceTypeID(trimmedType),
              let service = QueryServiceFactory.shared.service(withTypeId: resolvedType)
        else {
            throw QueryError(type: .unsupportedServiceType, message: request.serviceType)
        }

        guard let streamService = service as? StreamService else {
            let message =
                "\(request.serviceType) is not stream service, which does not support 'streamTranslate'. Please use 'translate' instead."
            throw QueryError(type: .api, message: message)
        }

        let (resolvedFrom, resolvedTo) = try await resolveLanguages(
            text: request.text,
            sourceLanguage: request.sourceLanguage,
            targetLanguage: request.targetLanguage.isEmpty ? nil : request.targetLanguage
        )

        var resolvedRequest = request
        resolvedRequest.sourceLanguage = resolvedFrom.code
        resolvedRequest.targetLanguage = resolvedTo.code
        resolvedRequest.serviceType = resolvedType

        let chatStream = try await streamService.streamTranslate(request: resolvedRequest)
        return LocalStreamTranslation(
            streamService: streamService,
            chatStream: chatStream,
            fallbackModel: streamService.model,
            sourceLanguage: resolvedFrom,
            targetLanguage: resolvedTo,
            serviceType: resolvedType
        )
    }

    /// Unified translation entry point for CLI: streams chunks when supported and requested,
    /// and otherwise falls back cleanly to non-streaming execution.
    func translateForCLI(
        payload: CLITranslatePayload,
        onChunk: @Sendable (String) async throws -> ()
    ) async throws
        -> CLITranslateResult {
        let requestedService = payload.serviceTypes?.first ?? payload.serviceType
        let resolvedType = resolveServiceTypeID(requestedService, window: payload.window)
        guard let service = QueryServiceFactory.shared.service(withTypeId: resolvedType) else {
            throw LocalAPIError(
                code: .unsupportedService,
                message: "Unsupported service type: \(resolvedType)"
            )
        }

        if let appleDictionary = service as? AppleDictionary, let names = payload.appleDictionaryNames {
            appleDictionary.appleDictionaryNames = names
        }

        let (resolvedFrom, resolvedTo) = try await resolveLanguages(
            text: payload.text,
            sourceLanguage: payload.sourceLanguage,
            targetLanguage: payload.targetLanguage
        )

        let request = TranslationRequest(
            text: payload.text,
            sourceLanguage: resolvedFrom.code,
            targetLanguage: resolvedTo.code,
            serviceType: resolvedType,
            appleDictionaryNames: payload.appleDictionaryNames,
            queryType: queryTextType(from: payload.queryMode)
        )

        let (output, queryResult) = try await executeTranslation(
            service: service,
            request: request,
            stream: payload.stream,
            recordVocabulary: payload.recordVocabulary,
            onChunk: onChunk
        )

        var favoriteResult: CLIActionResult?
        if payload.addToFavorites == true {
            let insertedID = await MainActor.run {
                QueryRecordManager.shared.addRecord(
                    queryText: payload.text,
                    fromLanguage: output.sourceLanguage,
                    toLanguage: output.targetLanguage,
                    translatedResult: output.translatedText,
                    to: .favorites
                )
            }
            let message = insertedID != nil ? "Added to favorites" : "Already in favorites"
            favoriteResult = CLIActionResult(ok: true, message: message)
        }

        var ankiResult: CLIActionResult?
        if payload.addToAnki == true {
            if let queryResult {
                ankiResult = await addAnkiNote(result: queryResult)
            } else {
                ankiResult = CLIActionResult(ok: false, message: "No query result available for Anki")
            }
        }

        return CLITranslateResult(
            translatedText: output.translatedText,
            sourceLanguage: output.sourceLanguage.code,
            targetLanguage: output.targetLanguage.code,
            serviceType: output.serviceType,
            serviceName: service.name(),
            htmlStrings: output.htmlStrings,
            dictionaryEntry: encodeJSONValue(output.dictionaryEntry),
            favoriteResult: favoriteResult,
            ankiResult: ankiResult
        )
    }

    // MARK: - Vocabulary Recording

    /// Appends a completed non-streaming query to the vocabulary notebook when it has content.
    func recordVocabularyEntry(service: QueryService, result: QueryResult) {
        guard result.error == nil else { return }
        let text = result.queryText
        let shouldRecord = !service.isStream() || result.isStreamFinished
        let hasContent = !text.isEmpty
            && (result.dictionaryEntry != nil
                || !(result.translatedText ?? "").isEmpty
                || !(result.htmlString ?? "").isEmpty)
        guard shouldRecord, hasContent else { return }
        VocabularyNotebookService.shared.append(queryModel: result.queryModel, result: result)
    }

    /// Appends a completed streamed query to the vocabulary notebook.
    func recordStreamedVocabularyEntry(result: QueryResult, accumulatedText: String) {
        guard result.error == nil, !accumulatedText.isEmpty else { return }
        result.translatedResults = accumulatedText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        VocabularyNotebookService.shared.append(queryModel: result.queryModel, result: result)
    }

    // MARK: - OCR

    func ocr(imageData: Data, sourceLanguage: String?) async throws -> CLIOCRResult {
        guard let image = NSImage(data: imageData) else {
            throw QueryError(type: .parameter, message: "Invalid image data")
        }
        return try await ocr(image: image, sourceLanguage: sourceLanguage)
    }

    func ocr(payload: CLIOCRPayload) async throws -> CLIOCRResult {
        let image: NSImage
        switch payload.source {
        case .file:
            guard let path = payload.imagePath, !path.isEmpty else {
                throw LocalAPIError(code: .invalidInput, message: "Missing image path")
            }
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LocalAPIError(code: .invalidInput, message: "Image file not found: \(path)")
            }
            guard let loaded = NSImage(contentsOf: url) else {
                throw LocalAPIError(code: .invalidInput, message: "Failed to load image: \(path)")
            }
            image = loaded

        case .data:
            guard let base64 = payload.imageDataBase64,
                  let data = Data(base64Encoded: base64),
                  let loaded = NSImage(data: data)
            else {
                throw LocalAPIError(code: .invalidInput, message: "Invalid base64 image data")
            }
            image = loaded

        case .clipboard:
            let pasteboardImageData: Data? = await MainActor.run {
                NSPasteboard.general.image?.tiffRepresentation
            }
            guard let pasteboardImageData, let loaded = NSImage(data: pasteboardImageData) else {
                throw LocalAPIError(code: .invalidInput, message: "No image found in clipboard")
            }
            image = loaded

        case .screenshot:
            image = try await captureScreenshotImage()
        }

        var result = try await ocr(image: image, sourceLanguage: payload.sourceLanguage, engine: payload.engine)
        if payload.translate == true, !result.ocrText.isEmpty {
            let translated = try await translateForCLI(
                payload: CLITranslatePayload(
                    text: result.ocrText,
                    sourceLanguage: result.sourceLanguage,
                    targetLanguage: payload.targetLanguage,
                    serviceType: payload.serviceType,
                    stream: false,
                    recordVocabulary: false
                ),
                onChunk: { _ in }
            )
            result.translatedText = translated.translatedText
            result.targetLanguage = translated.targetLanguage
            result.serviceType = translated.serviceType
        }
        return result
    }

    // MARK: - Detect & Selected Text

    func detect(text: String) async throws -> CLIDetectResult {
        let queryModel = try await LanguageDetector().detectText(text)
        return CLIDetectResult(sourceLanguage: queryModel.detectedLanguage.code)
    }

    func selectedText() async throws -> CLISelectedTextResult {
        let selected = try await SelectedTextManager.shared.getSelectedText(strategy: .auto)
        return CLISelectedTextResult(selectedText: selected)
    }

    // MARK: - Services & Status

    func listServices(
        enabledOnly: Bool,
        window: CLIWindowTarget? = nil,
        ocrOnly: Bool = false,
        ttsOnly: Bool = false
    )
        -> [CLIServiceInfo] {
        let targetWindow = mapWindowType(window ?? .fixed)
        let storage = ServiceStore.shared
        let enabledIDs = Set(storage.enabledServiceTypeIDs(targetWindow))
        let ocrIDs = Set(OCRController.ocrServiceOptions.map(\.id))
        let ttsTypes = Set(TTSServiceType.allCases.map(\.rawValue))
        var seen = Set<String>()
        var orderedIDs = storage.allServiceTypes(targetWindow).filter { seen.insert($0).inserted }

        if !enabledOnly {
            for typeID in QueryServiceFactory.shared.allServiceTypeIDs where seen.insert(typeID).inserted {
                orderedIDs.append(typeID)
            }
        }

        return orderedIDs.compactMap { id in
            guard let metadata = QueryServiceFactory.shared.metadata(withTypeId: id) else {
                return nil
            }
            let enabled = enabledIDs.contains(id)
            if enabledOnly, !enabled {
                return nil
            }
            let supportsOCR = ocrIDs.contains(id)
            let supportsTTS = ttsTypes.contains(metadata.serviceType.rawValue)
            if ocrOnly, !supportsOCR {
                return nil
            }
            if ttsOnly, !supportsTTS {
                return nil
            }
            return CLIServiceInfo(
                id: id,
                serviceType: metadata.serviceType.rawValue,
                uuid: metadata.uuid,
                name: metadata.title,
                isStream: metadata.isStream,
                allowsMultipleInstances: metadata.allowsMultipleInstances,
                enabled: enabled,
                supportsOCR: supportsOCR,
                supportsTTS: supportsTTS
            )
        }
    }

    @MainActor
    func status(socketPath: String) -> CLIStatusInfo {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return CLIStatusInfo(
            bundleIdentifier: bundle.bundleIdentifier ?? "com.izual.Easydict",
            version: version,
            build: build,
            socketPath: socketPath,
            httpServerEnabled: Defaults[.enableHTTPServer],
            httpPort: VaporServer.shared.httpPort
        )
    }

    // MARK: - Window Query & Global Actions

    @MainActor
    func triggerQuery(payload: CLIQueryPayload) throws -> CLIActionResult {
        var windowType = mapWindowType(payload.window)
        let manager = QueryWindowManager.shared
        if windowType == .main {
            if AppConfiguration.shared.hideMainWindow {
                windowType = .fixed
            } else if manager.window(with: .main) == nil {
                manager.showMainWindowIfNeeded()
            }
        }

        if let imagePath = payload.imagePath, !imagePath.isEmpty {
            let url = URL(fileURLWithPath: imagePath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LocalAPIError(code: .invalidInput, message: "Image file not found: \(imagePath)")
            }
            guard let image = NSImage(contentsOf: url) else {
                throw LocalAPIError(code: .invalidInput, message: "Failed to load image: \(imagePath)")
            }

            manager.showFloating(windowType, queryText: nil, autoQuery: false, actionType: .ocrQuery)
            if let window = manager.window(with: windowType) {
                applyLanguageOverrides(
                    sourceLanguage: payload.sourceLanguage,
                    targetLanguage: payload.targetLanguage,
                    to: window
                )
                window.controller.startOCRImage(
                    image,
                    actionType: .ocrQuery,
                    autoQuery: payload.autoQuery ?? AppConfiguration.shared.autoQueryOCRText,
                    captureScreen: nil
                )
            }
            return CLIActionResult(ok: true, message: "Triggered OCR query window")
        }

        let text = payload.text ?? ""
        let shouldAutoQuery = payload.autoQuery ?? !text.isEmpty
        let hasLanguageOverride = (payload.sourceLanguage?.isEmpty == false)
            || (payload.targetLanguage?.isEmpty == false)

        manager.showFloating(
            windowType,
            queryText: text.isEmpty ? nil : text,
            autoQuery: hasLanguageOverride ? false : shouldAutoQuery,
            actionType: .invokeQuery
        )

        if hasLanguageOverride, let window = manager.window(with: windowType) {
            applyLanguageOverrides(
                sourceLanguage: payload.sourceLanguage,
                targetLanguage: payload.targetLanguage,
                to: window
            )
            if shouldAutoQuery, !text.isEmpty {
                window.controller.startQueryText(text, actionType: .invokeQuery)
            }
        }
        return CLIActionResult(ok: true, message: "Triggered query window")
    }

    @MainActor
    func triggerAction(name: String) throws -> CLIActionResult {
        guard let action = resolveShortcutAction(name) else {
            let validNames = Self.supportedCLIActionNames.joined(separator: ", ")
            throw LocalAPIError(
                code: .invalidInput,
                message: "Unknown action '\(name)'. Supported actions: \(validNames)"
            )
        }
        action.executeAction()
        return CLIActionResult(ok: true, message: "Executed action '\(name)'")
    }

    func resolveServiceTypeID(_ requested: String?, window: CLIWindowTarget? = nil) -> String {
        if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
            return canonicalServiceTypeID(requested) ?? requested
        }

        let targetWindow = mapWindowType(window ?? .fixed)
        let enabled = ServiceStore.shared.enabledServices(targetWindow)
        if let preferred = enabled.first(where: { $0.supportedQueryType().contains(.translation) }) {
            return preferred.serviceTypeWithUniqueIdentifier()
        }
        if let first = enabled.first {
            return first.serviceTypeWithUniqueIdentifier()
        }
        return ServiceType.apple.rawValue
    }
}

// MARK: - LocalAPIService Helpers

extension LocalAPIService {
    fileprivate static let supportedCLIActionNames: [String] = [
        "input-translate",
        "snip-translate",
        "select-translate",
        "toggle-auto-select-text",
        "show-mini-window",
        "pasteboard-translate",
        "polish-and-replace",
        "translate-and-replace",
        "silent-screenshot-ocr",
        "screenshot-ocr",
        "pasteboard-ocr",
        "show-ocr-window",
    ]

    @MainActor
    fileprivate func applyLanguageOverrides(
        sourceLanguage: String?,
        targetLanguage: String?,
        to window: QueryWindow
    ) {
        let model = window.controller.session.model
        if let source = sourceLanguage, !source.isEmpty {
            model.userSourceLanguage = source.lowercased() == "auto"
                ? .auto
                : TranslationLanguage.language(fromCode: source)
        }
        if let target = targetLanguage, !target.isEmpty {
            model.userTargetLanguage = target.lowercased() == "auto"
                ? .auto
                : TranslationLanguage.language(fromCode: target)
        }
        window.controller.table.language.queryModel = model
    }

    func canonicalServiceTypeID(_ requested: String) -> String? {
        if QueryServiceFactory.shared.metadata(withTypeId: requested) != nil {
            return requested
        }
        let parts = requested.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let typePrefix = String(parts[0]).lowercased()
        if let canonicalType = QueryServiceFactory.shared.allServiceTypeIDs.first(where: {
            $0.lowercased() == typePrefix
        }) {
            if parts.count == 2 {
                return "\(canonicalType)#\(parts[1])"
            }
            return canonicalType
        }

        // Fall back to matching configured or built-in service display names (case-insensitive).
        let lowered = requested.lowercased()
        let storage = ServiceStore.shared
        var seen = Set<String>()
        var candidates = [QueryWindowType.fixed, .main, .mini]
            .flatMap { storage.allServiceTypes($0) }
            .filter { seen.insert($0).inserted }
        for typeID in QueryServiceFactory.shared.allServiceTypeIDs where seen.insert(typeID).inserted {
            candidates.append(typeID)
        }
        for id in candidates {
            if let metadata = QueryServiceFactory.shared.metadata(withTypeId: id),
               metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowered {
                return id
            }
        }
        return nil
    }

    func executeTranslation(
        service: QueryService,
        request: TranslationRequest,
        stream: Bool,
        recordVocabulary: Bool,
        onChunk: @Sendable (String) async throws -> ()
    ) async throws
        -> (LocalTranslationOutput, QueryResult?) {
        if let streamService = service as? StreamService, streamService.usesStreamingTransport {
            let output = try await streamTranslateAggregated(
                streamService: streamService,
                request: request,
                recordVocabulary: recordVocabulary,
                onChunk: { chunk in
                    if stream {
                        try await onChunk(chunk)
                    }
                }
            )
            if let result = streamService.result,
               (result.translatedText ?? "").isEmpty,
               !output.translatedText.isEmpty {
                result.translatedResults = output.translatedText
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
            }
            return (output, streamService.result)
        }

        let result = try await service.translate(request: request)
        if recordVocabulary {
            recordVocabularyEntry(service: service, result: result)
        }
        let html = service is MDictService ? result.htmlString : nil
        let text = html.map(Self.dictionaryText) ?? result.translatedText ?? ""
        let resolvedTo = TranslationLanguage.language(fromCode: request.targetLanguage)
        let output = LocalTranslationOutput(
            translatedText: text,
            sourceLanguage: result.from,
            targetLanguage: resolvedTo,
            serviceType: request.serviceType,
            htmlStrings: html.map { [$0] } ?? result.htmlStrings,
            dictionaryEntry: result.dictionaryEntry
        )
        return (output, result)
    }

    /// Extract readable entries without loading resources or running dictionary scripts.
    fileprivate static func dictionaryText(_ html: String) -> String {
        guard let document = try? XMLDocument(
                  xmlString: html,
                  options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]
              ),
              let body = try? document.nodes(forXPath: "//body").first else { return html }
        for node in (try? body.nodes(forXPath: ".//script | .//style")) ?? [] {
            node.detach()
        }
        let text = (try? body.nodes(forXPath: ".//text()"))?
            .compactMap { $0.stringValue?.trim() }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard let text, !text.isEmpty else { return html }
        return text
    }

    fileprivate func streamTranslateAggregated(
        streamService: StreamService,
        request: TranslationRequest,
        recordVocabulary: Bool,
        onChunk: @Sendable (String) async throws -> ()
    ) async throws
        -> LocalTranslationOutput {
        let chatStream = try await streamService.streamTranslate(request: request)
        var accumulatedText = ""
        for try await chatResult in chatStream {
            try Task.checkCancellation()
            if let content = chatResult.content, !content.isEmpty {
                accumulatedText += content
                try await onChunk(content)
            }
        }
        // Cancellation while awaiting the next chunk can end iteration without throwing.
        try Task.checkCancellation()
        if recordVocabulary, let result = streamService.result {
            recordStreamedVocabularyEntry(result: result, accumulatedText: accumulatedText)
        }
        let sourceLanguage = request.sourceLanguage.map { TranslationLanguage.language(fromCode: $0) } ?? .auto
        let targetLanguage = TranslationLanguage.language(fromCode: request.targetLanguage)
        return LocalTranslationOutput(
            translatedText: accumulatedText,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            serviceType: request.serviceType,
            htmlStrings: nil,
            dictionaryEntry: streamService.result?.dictionaryEntry
        )
    }

    fileprivate func ocr(
        image: NSImage,
        sourceLanguage: String?,
        engine: String? = nil
    ) async throws
        -> CLIOCRResult {
        let queryModel = QueryModel()
        queryModel.ocrImage = image
        if let sourceLanguage, !sourceLanguage.isEmpty {
            queryModel.userSourceLanguage = TranslationLanguage.language(fromCode: sourceLanguage)
        } else {
            queryModel.userSourceLanguage = .auto
        }

        let recognition = OCRController(model: queryModel)
        let selectedService: QueryService
        if let engine = engine?.trimmingCharacters(in: .whitespacesAndNewlines), !engine.isEmpty {
            selectedService = try resolveOCRService(engine)
        } else {
            selectedService = recognition.ocrService
        }

        let result = try await recognition.ocr(using: selectedService)
        return CLIOCRResult(
            ocrText: result.mergedText,
            sourceLanguage: result.from.code,
            engine: selectedService.serviceTypeWithUniqueIdentifier()
        )
    }

    fileprivate func resolveOCRService(_ requested: String) throws -> QueryService {
        let lowered = requested.lowercased()
        if lowered == "apple" || lowered == "vision" || lowered == ServiceType.apple.rawValue.lowercased() {
            return AppleService.shared
        }

        let options = OCRController.ocrServiceOptions
        if let match = options.first(where: {
            $0.id.lowercased() == lowered || $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() == lowered
        }) {
            if match.id == ServiceType.apple.rawValue {
                return AppleService.shared
            }
            if let service = QueryServiceFactory.shared.service(withTypeId: match.id), service.supportsOCR() {
                return service
            }
        }

        if let canonical = canonicalServiceTypeID(requested),
           let service = QueryServiceFactory.shared.service(withTypeId: canonical),
           service.supportsOCR() {
            return service
        }

        let available = options.map(\.id).joined(separator: ", ")
        throw LocalAPIError(
            code: .unsupportedService,
            message: "Unsupported OCR engine '\(requested)'. Available engines: \(available)"
        )
    }

    fileprivate func captureScreenshotImage() async throws -> NSImage {
        try Task.checkCancellation()

        @MainActor
        final class CaptureState {
            nonisolated init() {}
            var isCancelled = false
            var sessionID: UUID?
        }

        let state = CaptureState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    if state.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard !Screenshot.shared.isTakingScreenshot else {
                        continuation.resume(
                            throwing: LocalAPIError(
                                code: .serviceError,
                                message: "Another screenshot capture is already in progress"
                            )
                        )
                        return
                    }
                    Screenshot.shared.startCapture { image, _, _ in
                        state.sessionID = nil
                        if let image {
                            continuation.resume(returning: image)
                        } else {
                            continuation.resume(
                                throwing: LocalAPIError(
                                    code: .cancelled,
                                    message: "Screenshot capture was cancelled"
                                )
                            )
                        }
                    }
                    state.sessionID = Screenshot.shared.captureSessionID
                }
            }
        } onCancel: {
            Task { @MainActor in
                state.isCancelled = true
                if let sessionID = state.sessionID, Screenshot.shared.captureSessionID == sessionID {
                    Screenshot.shared.finishCapture(nil)
                }
            }
        }
    }

    func resolveLanguages(
        text: String,
        sourceLanguage: String?,
        targetLanguage: String?
    ) async throws
        -> (TranslationLanguage, TranslationLanguage) {
        var from = TranslationLanguage.auto
        if let sourceLanguage, !sourceLanguage.isEmpty, sourceLanguage.lowercased() != "auto" {
            from = TranslationLanguage.language(fromCode: sourceLanguage)
        }

        if from == .auto {
            let queryModel = try await LanguageDetector().detectText(text)
            from = queryModel.detectedLanguage
        }

        let to: TranslationLanguage
        if let targetLanguage, !targetLanguage.isEmpty, targetLanguage.lowercased() != "auto" {
            to = TranslationLanguage.language(fromCode: targetLanguage)
        } else {
            to = LanguagePreferences.target(for: from)
        }

        return (from, to)
    }

    func queryTextType(from mode: CLIQueryMode?) -> QueryTextType {
        switch mode ?? .auto {
        case .auto:
            []
        case .translate:
            .translation
        case .dictionary:
            .dictionary
        case .sentence:
            .sentence
        }
    }

    func mapWindowType(_ target: CLIWindowTarget?) -> QueryWindowType {
        switch target {
        case .mini:
            .mini
        case .main:
            .main
        case .fixed:
            .fixed
        case nil:
            AppConfiguration.shared.shortcutSelectTranslateWindowType
        }
    }

    fileprivate func resolveShortcutAction(_ name: String) -> ShortcutAction? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "input-translate", "inputtranslate":
            return .inputTranslate
        case "snip-translate", "sniptranslate":
            return .snipTranslate
        case "select-translate", "selecttranslate":
            return .selectTranslate
        case "toggle-auto-select-text", "toggleautoselecttext":
            return .toggleAutoSelectText
        case "show-mini-window", "showminiwindow":
            return .showMiniWindow
        case "pasteboard-translate", "pasteboardtranslate":
            return .pasteboardTranslate
        case "polish-and-replace", "polishandreplace":
            return .polishAndReplace
        case "translate-and-replace", "translateandreplace":
            return .translateAndReplace
        case "silent-screenshot-ocr", "silentscreenshotocr":
            return .silentScreenshotOCR
        case "screenshot-ocr", "screenshotocr":
            return .screenshotOCR
        case "pasteboard-ocr", "pasteboardocr":
            return .pasteboardOCR
        case "show-ocr-window", "showocrwindow":
            return .showOCRWindow
        default:
            return nil
        }
    }

    func encodeJSONValue<T: Encodable>(_ value: T?) -> CLIJSONValue? {
        guard let value,
              let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(CLIJSONValue.self, from: data)
        else {
            return nil
        }
        return decoded
    }
}
