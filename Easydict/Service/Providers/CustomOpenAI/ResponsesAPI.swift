//
//  ResponsesAPI.swift
//  Easydict
//
//  Created by tisfeng on 2026/11/25.
//  Copyright © 2026 izual. All rights reserved.
//

import Alamofire
import Foundation
import OpenAI

// MARK: - ResponsesInputItem

struct ResponsesInputItem: Codable, Equatable, Sendable {
    let role: String
    let content: String
}

// MARK: - ResponsesInputMapper

/// Maps Easydict chat messages onto Responses API input items.
struct ResponsesInputMapper {
    /// Converts chat messages to Responses input.
    ///
    /// `tool` has no equivalent input role in this translation flow, so those messages are omitted.
    func inputItems(from messages: [ChatMessage]) -> [ResponsesInputItem] {
        messages.compactMap { message in
            let role: String
            switch message.role {
            case .system:
                role = "system"
            case .user:
                role = "user"
            case .assistant, .model:
                role = "assistant"
            case .tool:
                return nil
            }
            return ResponsesInputItem(role: role, content: message.content)
        }
    }
}

// MARK: - ResponsesImageInput

struct ResponsesImageInput: Encodable {
    // MARK: Lifecycle

    init(imageURL: String, prompt: String) {
        self.content = [
            ["type": "input_text", "text": prompt],
            ["type": "input_image", "image_url": imageURL],
        ]
    }

    // MARK: Internal

    let role = "user"
    let content: [[String: String]]
}

// MARK: - ResponsesRequest

private struct ResponsesRequest<Input: Encodable>: Encodable {
    let model: String
    let input: [Input]
    let stream: Bool
    /// Official OpenAI stores response objects unless this is false. Other hosts omit it.
    let store: Bool?
}

// MARK: - ResponsesResponse + Output

extension ResponsesResponse {
    /// Returns completed output. A non-completed status is a failed translation even when partial text exists.
    func requireOutputText() throws -> String {
        if let status = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           status != "completed" {
            throw QueryError(
                type: .api,
                message: String(
                    format: NSLocalizedString("service.openai.responses.error.status", comment: ""),
                    status
                ),
                errorDataMessage: error?.message ?? incompleteDetails?.reason
            )
        }
        guard let text = aggregatedOutputText else {
            throw QueryError(type: .noResult)
        }
        return text
    }
}

// MARK: - ResponsesAPITransport

/// Sends Responses requests using Alamofire for JSON and URLSession for SSE.
struct ResponsesAPITransport {
    // MARK: Internal

    /// Builds the JSON request shared by the streaming and non-streaming calls.
    func makeRequest(
        messages: [ChatMessage],
        model: String,
        url: URL,
        apiKey: String,
        stream: Bool
    ) throws
        -> URLRequest {
        try makeRequest(
            input: ResponsesInputMapper().inputItems(from: messages),
            model: model, url: url, apiKey: apiKey, stream: stream
        )
    }

    func makeRequest<Input: Encodable>(
        input: [Input], model: String, url: URL, apiKey: String, stream: Bool
    ) throws
        -> URLRequest {
        let body = ResponsesRequest(
            model: model,
            input: input,
            stream: stream,
            store: disablesStorage(for: url) ? false : nil
        )
        var request = URLRequest(url: url, timeoutInterval: AppConstants.llmRequestTimeoutInterval)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue(apiKey, forHTTPHeaderField: "api-key")
        }
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    /// Performs a non-streaming Responses request and returns its completed text.
    func requestText(_ request: URLRequest) async throws -> String {
        let response = await AF.request(request)
            .serializingData(automaticallyCancelling: true)
            .response
        try Task.checkCancellation()
        if let error = response.error {
            throw cancellationOrRequestError(error)
        }
        let data = response.data ?? Data()
        try throwIfHTTPError(data: data, statusCode: response.response?.statusCode)
        let decoded = try JSONDecoder().decode(ResponsesResponse.self, from: data)
        return try decoded.requireOutputText()
    }

    /// Validates the HTTP response before forwarding any SSE output.
    func stream(
        _ request: URLRequest,
        onText: (String) -> ()
    ) async throws {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        defer { bytes.task.cancel() }

        if let httpResponse = response as? HTTPURLResponse,
           !(200 ... 299).contains(httpResponse.statusCode) {
            var errorBody = Data()
            for try await byte in bytes.prefix(64 * 1024) {
                try Task.checkCancellation()
                errorBody.append(byte)
            }
            try throwIfHTTPError(data: errorBody, statusCode: httpResponse.statusCode)
        }
        try OpenAIStreamTransport().validate(response: response)
        try await consumeStream(bytes, onText: onText)
    }

    /// A terminal event ends consumption even when the gateway keeps the connection open.
    func consumeStream<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        onText: (String) -> ()
    ) async throws where Bytes.Element == UInt8 {
        var decoder = ResponsesSSEDecoder()
        var reducer = ResponsesStreamTextReducer()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard let event = decoder.consume(byte) else { continue }
            try consumeStreamPayload(event, reducer: &reducer, onText: onText)
            if case .completed = event { return }
        }
        try Task.checkCancellation()
        if let event = decoder.finish() {
            try consumeStreamPayload(event, reducer: &reducer, onText: onText)
            if case .completed = event { return }
            try Task.checkCancellation()
        }
        throw QueryError(
            type: .api,
            message: NSLocalizedString("service.openai.responses.error.truncated_stream", comment: "")
        )
    }

    // MARK: Private

    /// Official Responses storage keeps request text for 30 days unless `store` is false.
    private func disablesStorage(for url: URL) -> Bool {
        url.host?.lowercased() == "api.openai.com"
    }

    private func throwIfHTTPError(data: Data, statusCode: Int?) throws {
        guard let statusCode, !(200 ... 299).contains(statusCode) else {
            return
        }
        if let apiError = try? JSONDecoder().decode(APIErrorResponse.self, from: data) {
            throw apiError
        }
        throw QueryError(
            type: .api,
            message: String(
                format: NSLocalizedString("service.openai.responses.error.http_status", comment: ""),
                statusCode
            ),
            errorDataMessage: String(data: data, encoding: .utf8)
        )
    }

    private func consumeStreamPayload(
        _ classification: ResponsesStreamClassification,
        reducer: inout ResponsesStreamTextReducer,
        onText: (String) -> ()
    ) throws {
        if case let .failure(reason, details) = classification {
            throw QueryError(type: .api, message: streamFailureMessage(reason), errorDataMessage: details)
        }
        for text in reducer.texts(from: classification) {
            onText(text)
        }
    }

    private func streamFailureMessage(_ reason: ResponsesStreamClassification.FailureReason) -> String {
        switch reason {
        case let .providerMessage(message):
            return message
        case let .incomplete(reason):
            return String(
                format: NSLocalizedString("service.openai.responses.error.incomplete", comment: ""),
                reason
            )
        case let .eventType(type):
            return String(
                format: NSLocalizedString("service.openai.responses.error.stream_event", comment: ""),
                type
            )
        case .undecodableEvent:
            return NSLocalizedString("service.openai.responses.error.undecodable_event", comment: "")
        }
    }

    private func cancellationOrRequestError(_ error: AFError) -> Error {
        if error.isExplicitlyCancelledError {
            return CancellationError()
        }
        if case let .sessionTaskFailed(underlying) = error {
            if underlying is CancellationError {
                return CancellationError()
            }
            if let urlError = underlying as? URLError, urlError.code == .cancelled {
                return CancellationError()
            }
            let nsError = underlying as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                return CancellationError()
            }
        }
        return error
    }
}

// MARK: - BaseOpenAIService + Responses

extension BaseOpenAIService {
    func responsesImageText(
        _ imageURL: String, prompt: String, url: URL, stream: Bool, onDelta: @Sendable (String) -> ()
    ) async throws
        -> String {
        let transport = ResponsesAPITransport()
        let request = try transport.makeRequest(
            input: [ResponsesImageInput(imageURL: imageURL, prompt: prompt)],
            model: model, url: url, apiKey: apiKey, stream: stream
        )
        try Task.checkCancellation()
        guard stream else { return try await transport.requestText(request) }
        var text = ""
        try await transport.stream(request) { delta in
            text += delta
            onDelta(delta)
        }
        try Task.checkCancellation()
        guard !text.isEmpty else { throw QueryError(type: .noResult) }
        return text
    }

    /// Translates through the Responses API using the same cancellation slots as Chat Completions.
    func responsesContentStream(
        messages: [ChatMessage]
    )
        -> AsyncThrowingStream<String, any Error> {
        do {
            let endpoint = try validateChatStreamRequest()
            let url = OpenAIEndpointAdapter().requestURL(endpoint: endpoint, apiType: .responses)
            result.isStreamFinished = false
            let transport = ResponsesAPITransport()
            let request = try transport.makeRequest(
                messages: messages,
                model: model,
                url: url,
                apiKey: apiKey,
                stream: usesStreamingTransport
            )
            if usesStreamingTransport {
                return responsesResultStream(transport: transport, request: request)
            }
            return responsesNonStreamingResult(transport: transport, request: request)
        } catch {
            return failedContentStream(error: error)
        }
    }

    // MARK: Private

    private func responsesResultStream(
        transport: ResponsesAPITransport,
        request: URLRequest
    )
        -> AsyncThrowingStream<String, any Error> {
        let taskControl = streamTaskControl
        return AsyncThrowingStream { continuation in
            let identifier = UUID()
            responsesNonStreamingControl.cancel()
            nonStreamingTask?.cancel()
            nonStreamingTask = nil
            taskControl.begin(identifier: identifier)
            let task = Task {
                defer { taskControl.finish(identifier: identifier) }
                do {
                    try await transport.stream(request) { text in
                        continuation.yield(text)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish()
                } catch let error as NSError
                    where error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            taskControl.install(task, identifier: identifier)
            continuation.onTermination = { @Sendable _ in
                taskControl.cancel(identifier: identifier)
            }
        }
    }

    private func responsesNonStreamingResult(
        transport: ResponsesAPITransport,
        request: URLRequest
    )
        -> AsyncThrowingStream<String, any Error> {
        let taskControl = responsesNonStreamingControl
        return AsyncThrowingStream { continuation in
            let identifier = UUID()
            streamTaskControl.cancel()
            nonStreamingTask?.cancel()
            nonStreamingTask = nil
            taskControl.begin(identifier: identifier)
            let task = Task {
                defer { taskControl.finish(identifier: identifier) }
                do {
                    let text = try await transport.requestText(request)
                    continuation.yield(text)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch let error as NSError
                    where error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            taskControl.install(task, identifier: identifier)
            continuation.onTermination = { @Sendable _ in
                taskControl.cancel(identifier: identifier)
            }
        }
    }
}
