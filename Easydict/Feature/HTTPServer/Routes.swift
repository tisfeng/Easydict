//
//  Routes.swift
//  Easydict
//
//  Created by tisfeng on 2024/7/15.
//  Copyright © 2024 izual. All rights reserved.
//

import AppKit
import OpenAI
import Vapor

func routes(_ app: Application, access: HTTPTranslationAccess) throws {
    app.get { _ async in
        "Hello, Welcome to Easydict server!"
    }

    /// Translate text
    app.post("translate") { req async throws -> Response in
        let request = try req.content.decode(TranslationRequest.self)
        guard let service = try await translationService(for: request.serviceType, access: access) else {
            return try disabledServiceResponse(for: request.serviceType)
        }

        let output = try await LocalAPIService.shared.translate(request: request, service: service)
        let response = TranslationResponse(
            translatedText: output.translatedText,
            sourceLanguage: output.sourceLanguage.code,
            HTMLStrings: output.htmlStrings,
            dictionaryEntry: output.dictionaryEntry
        )
        return try await response.encodeResponse(for: req)
    }

    app.post("streamTranslate") { req async throws -> Response in
        let request = try req.content.decode(TranslationRequest.self)
        guard let service = try await translationService(for: request.serviceType, access: access) else {
            return try disabledServiceResponse(for: request.serviceType)
        }

        let streamTranslation = try await LocalAPIService.shared.startStreamTranslate(
            request: request,
            service: service
        )
        let recordVocabulary = request.recordVocabulary
        let headers = HTTPHeaders([
            ("Content-Type", "text/event-stream"),
            ("Cache-Control", "no-cache"),
            ("Connection", "keep-alive"),
        ])

        let asyncBodyStream: @Sendable (AsyncBodyStreamWriter) async throws -> () = { writer in
            var accumulatedText = ""
            var streamError: Error?
            do {
                for try await chatResult in streamTranslation.chatStream {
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
                if let errorJson = makeJSONErrorMessage(error, fallbackModel: streamTranslation.fallbackModel) {
                    let data = "data: \(errorJson)\n\n"
                    try await writer.write(.buffer(.init(string: data)))
                }
            }

            // `streamError == nil` after the loop proves normal completion.
            if recordVocabulary, streamError == nil, let result = streamTranslation.streamService.result {
                LocalAPIService.shared.recordStreamedVocabularyEntry(
                    result: result,
                    accumulatedText: accumulatedText
                )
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
        let result = try await LocalAPIService.shared.ocr(
            imageData: request.imageData,
            sourceLanguage: request.sourceLanguage
        )

        return OCRResponse(
            ocrText: result.ocrText,
            sourceLanguage: result.sourceLanguage
        )
    }

    /// Detect language
    app.post("detect") { req async throws -> DetectResponse in
        let request = try req.content.decode(DetectRequest.self)
        let result = try await LocalAPIService.shared.detect(text: request.text)
        return DetectResponse(sourceLanguage: result.sourceLanguage)
    }

    /// Get selected text
    app.get("selectedText") { _ async throws -> GetSelectedTextResponse in
        let result = try await LocalAPIService.shared.selectedText()
        return GetSelectedTextResponse(selectedText: result.selectedText)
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
