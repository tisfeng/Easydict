//
//  ClaudeService.swift
//  Easydict
//
//  Created by zkbkb on 2026/4/1.
//  Copyright © 2026 izual. All rights reserved.
//

import Alamofire
import Defaults
import Foundation

// MARK: - ClaudeService

/// Claude translation service using the Anthropic Messages API.
/// Documentation: https://docs.anthropic.com/en/api/messages
public final class ClaudeService: StreamService {
    // MARK: Public

    public override func supportsOCR() -> Bool { true }

    public override func cancelStream() {
        taskLock.withLock {
            currentTask?.cancel()
            currentTask = nil
        }
    }

    public override func serviceType() -> ServiceType {
        .claude
    }

    public override func link() -> String? {
        "https://claude.ai/"
    }

    public override func name() -> String {
        NSLocalizedString("service.claude.name", comment: "The name of Claude Translate")
    }

    // MARK: Internal

    override var defaultModels: [String] {
        ClaudeModel.allCases.map(\.rawValue)
    }

    override var defaultModel: String {
        ClaudeModel.claude_sonnet_5_5.rawValue
    }

    override var defaultEndpoint: String {
        "https://api.anthropic.com/v1/messages"
    }

    override var observeKeys: [Defaults.Key<String>] {
        [apiKeyKey, supportedModelsKey]
    }

    // MARK: Remote Models

    override var canFetchRemoteModels: Bool {
        true
    }

    override func recognizeImage(
        _ imageURL: String, prompt: String, onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        guard !apiKey.isEmpty else { throw QueryError(type: .missingSecretKey, message: "Claude API key is empty.") }
        let content = try OCRImageInput(imageURL).anthropicContent(prompt: prompt)
        var body = buildRequestBody(systemPrompt: "", messages: [])
        body["messages"] = [["role": "user", "content": content]]
        let request = try createURLRequest(body: body)
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        try await validateHTTPResponse(response, asyncBytes: bytes)
        var text = ""
        try await processStreamBytes(bytes) { delta in
            text += delta
            onDelta(delta)
        }
        return text
    }

    override func contentStreamTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let queryType = queryType(text: text, from: from, to: to)

            let task = Task {
                do {
                    guard !apiKey.isEmpty else {
                        throw QueryError(type: .missingSecretKey, message: "Claude API key is empty.")
                    }

                    let chatQueryParam = ChatQueryParam(
                        text: text,
                        sourceLanguage: from,
                        targetLanguage: to,
                        queryType: queryType,
                        enableSystemPrompt: true
                    )

                    let messages = chatMessageDicts(chatQueryParam)
                    let (systemPrompt, userMessages) = separateSystemMessages(messages)
                    let requestBody = buildRequestBody(
                        systemPrompt: systemPrompt,
                        messages: userMessages
                    )
                    let urlRequest = try createURLRequest(body: requestBody)

                    let (asyncBytes, response) = try await URLSession.shared.bytes(for: urlRequest)
                    try await validateHTTPResponse(response, asyncBytes: asyncBytes)

                    try await processStreamBytes(asyncBytes) { continuation.yield($0) }
                    continuation.finish()
                } catch is CancellationError {
                    logInfo("Claude task was cancelled.")
                    continuation.finish()
                } catch {
                    logError("Claude translate error: \(error)")
                    continuation.finish(throwing: error)
                }
            }

            taskLock.withLock {
                if let currentTask, !currentTask.isCancelled {
                    currentTask.cancel()
                }
                currentTask = task
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    override func serviceChatMessageModels(_ chatQuery: ChatQueryParam) -> [Any] {
        let messages = chatMessageDicts(chatQuery)
        let (_, userMessages) = separateSystemMessages(messages)
        return userMessages.map { ["role": $0.role.rawValue, "content": $0.content] }
    }

    override func fetchRemoteModelIDs() async throws -> [String] {
        let trimmedAPIKey = apiKey.trim()
        guard !trimmedAPIKey.isEmpty else {
            throw QueryError(type: .missingSecretKey, message: "Claude API key is empty.")
        }

        var ids: [String] = []
        var afterID: String?
        var seenAfterIDs = Set<String>()
        repeat {
            let data = try await fetchRemoteModelData(
                url: try remoteModelsURL(afterID: afterID),
                headers: HTTPHeaders([
                    HTTPHeader(name: "x-api-key", value: trimmedAPIKey),
                    HTTPHeader(name: "anthropic-version", value: anthropicVersion),
                    .accept("application/json"),
                ])
            )

            guard let modelList = try? JSONDecoder().decode(ClaudeModelListResponse.self, from: data) else {
                throw QueryError(type: .api, message: "Invalid models response")
            }
            ids.append(contentsOf: modelList.data.map(\.id))
            if modelList.hasMore, let nextID = modelList.lastID, !nextID.isEmpty,
               seenAfterIDs.insert(nextID).inserted {
                afterID = nextID
            } else {
                afterID = nil
            }
        } while afterID != nil

        return normalizedRemoteModelIDs(ids)
    }

    // MARK: Private

    /// The Anthropic API version header value.
    private let anthropicVersion = "2023-06-01"

    /// The per-request output token limit required by the Anthropic Messages API.
    /// This gives long translations room to complete while allowing shorter responses to end naturally.
    private let maxTokens = 32_000

    private let taskLock = NSLock()
    private var currentTask: Task<(), Never>?

    // MARK: - Message Construction

    /// Separates system messages from user/assistant messages.
    ///
    /// Anthropic requires system prompts as a top-level parameter, not in the messages array.
    /// This method extracts system-role messages and returns them separately.
    ///
    /// - Parameter messages: The full chat message list from `chatMessageDicts()`.
    /// - Returns: A tuple of (system prompt string, remaining user/assistant messages).
    private func separateSystemMessages(
        _ messages: [ChatMessage]
    )
        -> (String, [ChatMessage]) {
        var systemParts: [String] = []
        var otherMessages: [ChatMessage] = []

        for message in messages {
            if message.role == .system {
                systemParts.append(message.content)
            } else {
                otherMessages.append(message)
            }
        }

        return (systemParts.joined(separator: "\n\n"), otherMessages)
    }

    // MARK: - HTTP Request

    /// Builds the JSON request body for the Anthropic Messages API.
    private func buildRequestBody(
        systemPrompt: String,
        messages: [ChatMessage]
    )
        -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
        ]

        if !systemPrompt.isEmpty {
            body["system"] = systemPrompt
        }

        return body
    }

    /// Creates and configures a URLRequest for the Anthropic Messages API.
    ///
    /// Uses the user-configured endpoint (defaults to `https://api.anthropic.com/v1/messages`).
    /// Authentication uses `x-api-key` header instead of Bearer token.
    private func createURLRequest(body: [String: Any]) throws -> URLRequest {
        guard let url = URL(string: endpoint) else {
            throw QueryError(
                type: .api,
                message: "Invalid Claude API endpoint: \(endpoint)"
            )
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        return urlRequest
    }

    // MARK: - HTTP Response Validation

    /// Validates the HTTP response status code.
    ///
    /// When the API returns a non-2xx status, reads the error body to extract
    /// the actual error message from Anthropic's JSON error response.
    private func validateHTTPResponse(
        _ response: URLResponse,
        asyncBytes: URLSession.AsyncBytes
    ) async throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw QueryError(type: .api, message: "Invalid HTTP response from Claude API.")
        }

        guard !(200 ... 299).contains(httpResponse.statusCode) else {
            return
        }

        // Read the error response body (up to 4KB) to get the actual error message.
        let errorData = try await asyncBytes.prefix(4096).reduce(into: Data()) { $0.append($1) }

        var errorMessage = "Claude API error: HTTP \(httpResponse.statusCode)"
        if let errorBody = try? JSONDecoder().decode(ClaudeStreamError.self, from: errorData) {
            errorMessage = errorBody.error.message
        } else if let bodyString = String(data: errorData, encoding: .utf8), !bodyString.isEmpty {
            errorMessage = bodyString
        }

        throw QueryError(type: .api, errorDataMessage: errorMessage)
    }

    // MARK: - SSE Stream Parsing

    /// Processes SSE byte stream and yields translated text chunks.
    private func processStreamBytes(
        _ asyncBytes: URLSession.AsyncBytes,
        onDelta: (String) -> ()
    ) async throws {
        var dataBuffer = Data()
        var textBuffer = ""
        let bufferThreshold = 1024

        for try await byte in asyncBytes {
            try Task.checkCancellation()

            dataBuffer.append(byte)

            guard dataBuffer.count >= bufferThreshold || byte == 0x0A else {
                continue
            }

            if let text = String(data: dataBuffer, encoding: .utf8) {
                textBuffer.append(text)
                dataBuffer.removeAll()
                try processCompleteEvents(from: &textBuffer, onDelta: onDelta)
            }
        }

        if !dataBuffer.isEmpty, let text = String(data: dataBuffer, encoding: .utf8) {
            textBuffer.append(text)
        }
        try processCompleteEvents(from: &textBuffer, onDelta: onDelta)
    }

    /// Splits the text buffer on double-newlines and processes complete SSE events.
    /// Normalizes CRLF to LF before splitting to handle proxies that use CRLF framing.
    private func processCompleteEvents(
        from textBuffer: inout String,
        onDelta: (String) -> ()
    ) throws {
        // A trailing standalone `\r` may still pair with the next chunk's leading `\n`,
        // so only normalize completed line endings before splitting SSE events.
        let extractedEvents = ClaudeSSEParser.extractCompleteEvents(from: textBuffer)
        textBuffer = extractedEvents.remainingBuffer

        for event in extractedEvents.events {
            if let content = try ClaudeSSEParser.parseEvent(event) {
                onDelta(content)
            }
        }
    }

    private func remoteModelsURL(afterID: String?) throws -> URL {
        let queryItems = [
            URLQueryItem(name: "limit", value: "1000"),
            afterID.map { URLQueryItem(name: "after_id", value: $0) },
        ].compactMap { $0 }
        return try remoteModelsURL(queryItems: queryItems)
    }

    private func remoteModelsURL(queryItems: [URLQueryItem]) throws -> URL {
        guard let endpointURL = URL(string: endpoint.trim()), endpointURL.isValid,
              var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
        else {
            throw QueryError(type: .parameter, message: "Claude endpoint is invalid")
        }

        var parts = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.isEmpty {
            parts = ["v1"]
        } else if ["messages", "models"].contains(parts.last?.lowercased()) {
            parts.removeLast()
        }

        parts.append("models")
        let pageItemNames = Set(queryItems.map(\.name))
        let existingItems = components.queryItems?.filter { !pageItemNames.contains($0.name) } ?? []
        components.fragment = nil
        components.queryItems = existingItems + queryItems
        components.path = "/" + parts.joined(separator: "/")

        guard let url = components.url, url.isValid else {
            throw QueryError(type: .parameter, message: "Claude endpoint is invalid")
        }
        return url
    }
}

// MARK: - ClaudeModelListResponse

private struct ClaudeModelListResponse: Decodable {
    enum CodingKeys: String, CodingKey {
        case data
        case hasMore = "has_more"
        case lastID = "last_id"
    }

    let data: [ClaudeRemoteModel]
    let hasMore: Bool
    let lastID: String?
}

// MARK: - ClaudeRemoteModel

private struct ClaudeRemoteModel: Decodable {
    let id: String
}

// MARK: - ClaudeModel

enum ClaudeModel: String, CaseIterable {
    // Docs: https://docs.anthropic.com/en/docs/about-claude/models
    // Pricing: https://www.anthropic.com/pricing

    case claude_sonnet_5_5 = "claude-sonnet-5-5"
    case claude_haiku_5_5 = "claude-haiku-5-5"
    case claude_opus_5_5 = "claude-opus-5-5"
}

// MARK: - OCRImageInput

/// Split the app-generated data URL for transports requiring separate MIME and base64 fields.
struct OCRImageInput: Sendable {
    // MARK: Lifecycle

    init(_ url: String) throws {
        guard let comma = url.firstIndex(of: ","),
              ["data:image/png;base64", "data:image/jpeg;base64"].contains(String(url[..<comma])) else {
            throw QueryError(type: .parameter, message: "Invalid OCR image")
        }
        self.mimeType = String(url[..<comma].dropFirst(5).dropLast(7))
        self.data = String(url[url.index(after: comma)...])
    }

    // MARK: Internal

    let mimeType: String
    let data: String

    func anthropicContent(prompt: String) -> [[String: Any]] {
        [
            ["type": "image", "source": ["type": "base64", "media_type": mimeType, "data": data]],
            ["type": "text", "text": prompt],
        ]
    }
}
