//
//  vapor.swift
//  Easydict
//
//  Created by tisfeng on 2024/7/15.
//  Copyright © 2024 izual. All rights reserved.
//

import OpenAI
import SelectedTextKit
import Vapor

func routes(_ app: Application, access: HTTPTranslationAccess) throws {
    app.get { _ async in
        "Hello, Welcome to Easydict server!"
    }

    /// Translate text
    app.post("translate") { req async throws -> Response in
        let request = try req.content.decode(TranslationRequest.self)
        let appleDictionaryNames = request.appleDictionaryNames

        guard let service = try await translationService(for: request.serviceType, access: access) else {
            return try disabledServiceResponse(for: request.serviceType)
        }

        if let appleDictionary = service as? AppleDictionary, let appleDictionaryNames {
            appleDictionary.appleDictionaryNames = appleDictionaryNames
        }

        // StreamService.translate waits for the final result, regardless of the upstream transport.
        let result = try await service.translate(request: request)
        try Task.checkCancellation()
        if let error = result.error {
            throw error
        }

        var response = TranslationResponse(
            translatedText: result.translatedText ?? "",
            sourceLanguage: result.from.code
        )

        // Decode word result to DictionaryEntry
        if let entry = DictionaryEntry(wordResult: result.wordResult) {
            response.dictionaryEntry = entry
        }

        if service is AppleDictionary {
            response.HTMLStrings = result.htmlStrings
        }

        if request.recordVocabulary {
            recordVocabularyEntry(service: service, result: result)
        }

        return try await response.encodeResponse(for: req)
    }

    app.post("streamTranslate") { req async throws -> Response in
        let request = try req.content.decode(TranslationRequest.self)

        guard let service = try await translationService(for: request.serviceType, access: access) else {
            return try disabledServiceResponse(for: request.serviceType)
        }

        guard let streamService = service as? StreamService else {
            let message =
                "\(request.serviceType) is not stream service, which does not support 'streamTranslate'. Please use 'translate' instead."
            throw QueryError(type: .api, message: message)
        }

        let headers = HTTPHeaders([
            ("Content-Type", "text/event-stream"),
            ("Cache-Control", "no-cache"),
            ("Connection", "keep-alive"),
        ])

        let chatStream = try await streamService.streamTranslate(request: request)
        let fallbackModel = streamService.model
        let recordVocabulary = request.recordVocabulary

        let asyncBodyStream: @Sendable (AsyncBodyStreamWriter) async throws -> () = { writer in
            var accumulatedText = ""
            var streamError: Error?
            do {
                for try await chatResult in chatStream {
                    if let content = chatResult.content {
                        accumulatedText += content
                    }
                    if let json = chatResult.jsonString {
                        // SSE format https://developer.mozilla.org/en-US/docs/Web/API/Server-sent_events/Using-server-sent_events
                        let data = "data: \(json)\n\n"
                        try await writer.write(.buffer(.init(string: data)))
                    }
                }
            } catch {
                streamError = error
                if let errorJson = makeJSONErrorMessage(error, fallbackModel: fallbackModel) {
                    let data = "data: \(errorJson)\n\n"
                    try await writer.write(.buffer(.init(string: data)))
                }
            }

            // `streamError == nil` after the loop proves normal completion.
            if recordVocabulary, streamError == nil, let result = streamService.result {
                recordStreamedVocabularyEntry(result: result, accumulatedText: accumulatedText)
            }

            try await writer.write(.end)
        }

        return Response(
            headers: headers,
            body: .init(asyncStream: asyncBodyStream)
        )
    }

    /// OCR image data up to 10MB. https://docs.vapor.codes/basics/routing/
    app.on(.POST, "ocr", body: .collect(maxSize: "10mb")) { req async throws -> OCRResponse in
        let request = try req.content.decode(OCRRequest.self)

        let queryModel = QueryModel()
        queryModel.ocrImage = NSImage(data: request.imageData)

        var from = Language.auto
        if let sourceLanguage = request.sourceLanguage {
            from = Language.language(fromCode: sourceLanguage)
        }
        queryModel.userSourceLanguage = from

        let detectManager = DetectManager(model: queryModel)
        let result = try await detectManager.ocr()

        return OCRResponse(
            ocrText: result.mergedText,
            sourceLanguage: result.from.code
        )
    }

    /// Detect language
    app.post("detect") { req async throws -> DetectResponse in
        let request = try req.content.decode(DetectRequest.self)
        let queryModel = try await DetectManager().detectText(request.text)

        return DetectResponse(sourceLanguage: queryModel.detectedLanguage.code)
    }

    /// Get selected text
    app.get("selectedText") { _ async throws -> GetSelectedTextResponse in
        let selectedText = try await SelectedTextManager.shared.getSelectedText(strategy: .auto)
        return GetSelectedTextResponse(selectedText: selectedText)
    }
}

/// Only known but unauthorized IDs return nil, before service creation or SSE headers.
private func translationService(for id: String, access: HTTPTranslationAccess) async throws -> QueryService? {
    let allowed = try await MainActor.run {
        guard access.serviceIDs.contains(id) else {
            throw QueryError(type: .unsupportedServiceType, message: id)
        }
        return access.allowedServiceIDs.contains(id)
    }
    guard allowed else { return nil }
    guard let service = QueryServiceFactory.shared.service(withTypeId: id) else {
        throw QueryError(type: .unsupportedServiceType, message: id)
    }
    return service
}

private func disabledServiceResponse(for id: String) throws -> Response {
    struct Body: Encodable {
        let error = true
        let reason = "http_service_disabled"
        let serviceType: String
        let message: String
    }

    let response = Response(status: .forbidden)
    let body = Body(
        serviceType: id,
        message: "HTTP access is disabled for \(id). Enable it in Settings > Services > HTTP."
    )
    try response.content.encode(body, as: .json)
    return response
}

/// Appends a completed /translate query to the vocabulary notebook when it has
/// content. HTML-only dictionary results (Apple Dictionary, MDict) carry neither a word
/// result nor translated text, so a non-empty `htmlString` counts as content too.
private func recordVocabularyEntry(service: QueryService, result: QueryResult) {
    let text = result.queryText
    let shouldRecord = !service.isStream() || result.isStreamFinished
    let hasContent = !text.isEmpty
        && (result.wordResult != nil
            || !(result.translatedText ?? "").isEmpty
            || !(result.htmlString ?? "").isEmpty)
    guard shouldRecord, hasContent else {
        return
    }
    VocabularyNotebookService.shared.append(queryModel: result.queryModel, result: result)
}

/// Appends a completed HTTP stream to the vocabulary notebook. The SSE route consumes
/// `ChatStreamResult` directly, so it never restores `result.isStreamFinished` (left
/// false by the raw `contentStream`) nor fills `result.translatedResults`; the caller
/// supplies the accumulated text after proving normal completion.
private func recordStreamedVocabularyEntry(result: QueryResult, accumulatedText: String) {
    guard result.error == nil, !accumulatedText.isEmpty else {
        return
    }
    result.translatedResults = accumulatedText
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
    VocabularyNotebookService.shared.append(queryModel: result.queryModel, result: result)
}

private func makeJSONErrorMessage(_ error: Error, fallbackModel: String) -> String? {
    let queryError = QueryError.queryError(from: error)
    let errorMessage = queryError?.localizedDescription ?? error.localizedDescription

    guard let chatStreamResult = try? ChatStreamResult.create(
              content: errorMessage,
              model: fallbackModel
          ),
          let chunkData = chatStreamResult.jsonData,
          var errorDict = try? JSONSerialization.jsonObject(with: chunkData) as? [String: Any]
    else {
        return nil
    }

    errorDict["error"] = errorMessage
    guard let errorData = try? JSONSerialization.data(withJSONObject: errorDict) else {
        return nil
    }
    return String(data: errorData, encoding: .utf8)
}
