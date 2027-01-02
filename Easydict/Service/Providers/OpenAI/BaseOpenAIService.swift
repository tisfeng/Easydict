//
//  BaseOpenAIService.swift
//  Easydict
//
//  Created by tisfeng on 2024/3/28.
//  Copyright © 2024 izual. All rights reserved.
//

import Alamofire
import AsyncAlgorithms
import Defaults
import Foundation
import OpenAI

// MARK: - BaseOpenAIService

public class BaseOpenAIService: StreamService {
    // MARK: Open

    /// Whether this service exposes a streaming toggle in the settings UI.
    /// Only services with a visible toggle should persist streaming auto-disable after fallback validation.
    open var supportsStreamingToggle: Bool { false }

    open override func cancelStream() {
        streamTaskControl.cancel()
        responsesNonStreamingControl.cancel()
        nonStreamingTask?.cancel()
        nonStreamingTask = nil
    }

    // MARK: Public

    public override var deliversIncrementalTextResults: Bool { usesStreamingTransport }

    // MARK: Internal

    typealias OpenAIChatMessage = ChatQuery.ChatCompletionMessageParam

    override var ocrTranslationConfiguration: [String] {
        var configuration = super.ocrTranslationConfiguration
        if supportsAPITypePicker {
            configuration.append(apiType.rawValue)
        }
        return configuration
    }

    /// Whether the current request should use streaming transport.
    ///
    /// Validation may temporarily override the persisted toggle so transport choice must read
    /// from the effective runtime state instead of the stored configuration alone.
    override var usesStreamingTransport: Bool {
        streamingOverride ?? enableStreaming
    }

    override var canFetchRemoteModels: Bool {
        true
    }

    // Custom endpoints and newly listed models often have no modality metadata.
    override var acceptsOCRImages: Bool {
        switch resolvedModel(Defaults[modelKey]).lowercased() {
        case "deepseek-chat", "deepseek-reasoner", "ernie-4.5-turbo-128k", "glm-4-flash-250414",
             "glm-4.5-flash", "gpt-3.5-turbo", "gpt-4",
             "gpt-4-turbo-preview", "gpt-oss-20b", "gpt-oss-120b", "hy-mt2-lite", "hy-mt2-plus",
             "hy-mt2-pro", "o1-mini", "o3-mini", "openai/gpt-oss-20b", "openai/gpt-oss-120b":
            false
        default:
            true
        }
    }

    /// Reference to the in-flight non-streaming Chat Completions task so `cancelStream()` can cancel it.
    @nonobjc var nonStreamingTask: Task<(), Never>?

    @nonobjc let streamTaskControl = OpenAIStreamTaskControl()

    /// Identifier-aware slot for a non-streaming Responses request.
    /// A replacement query cancels the previous task, and a stale finish cannot clear the newer one.
    @nonobjc let responsesNonStreamingControl = OpenAIStreamTaskControl()

    /// Custom OpenAI exposes the Chat Completions / Responses picker.
    /// Built-in OpenAI-compatible services stay on Chat Completions.
    @nonobjc var supportsAPITypePicker: Bool { false }

    @nonobjc var apiTypeKey: Defaults.Key<OpenAIAPIType> {
        serviceDefaultsKey(.apiType, defaultValue: .chat)
    }

    @nonobjc var apiType: OpenAIAPIType {
        get { Defaults[apiTypeKey] }
        set { Defaults[apiTypeKey] = newValue }
    }

    @nonobjc var usesResponsesAPI: Bool {
        supportsAPITypePicker && apiType == .responses
    }

    override func contentStreamTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> AsyncThrowingStream<String, any Error> {
        let queryType = queryType(text: text, from: from, to: to)
        let chatQueryParam = ChatQueryParam(
            text: text,
            sourceLanguage: from,
            targetLanguage: to,
            queryType: queryType,
            enableSystemPrompt: true
        )

        if usesResponsesAPI {
            return responsesContentStream(messages: chatMessageDicts(chatQueryParam))
        }

        let chatHistory = serviceChatMessageModels(chatQueryParam)
        guard let chatHistory = chatHistory as? [OpenAIChatMessage] else {
            let error = QueryError(
                type: .parameter, message: "Failed to convert chat messages"
            )
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }

        return contentStream(messages: chatHistory)
    }

    /// Validates the service, automatically falling back to non-streaming if the endpoint
    /// returns an incorrect Content-Type (e.g. `application/json` instead of `text/event-stream`).
    override func validate() async -> QueryResult {
        let firstPassResult = await super.validate()
        // Snapshot uses cloned errors so the second `super.validate()` pass cannot mutate
        // first-pass diagnostics in place (`resetServiceResult()` reuses `self.result`).
        let firstPassSnapshot = ValidationResultSnapshot(result: firstPassResult)

        guard let firstPassError = firstPassSnapshot.error,
              firstPassError.type == .contentTypeMismatch,
              enableStreaming,
              supportsStreamingToggle
        else {
            return firstPassResult
        }

        // Retry without streaming using a temporary override (not persisted yet).
        // Only Custom OpenAI (and similar) exposes a streaming toggle; otherwise validation
        // must reflect streaming reality — a silent non-streaming retry would report success
        // while normal queries still use streaming and fail with the same mismatch.
        logInfo("Streaming validation failed with content-type mismatch, retrying without streaming...")
        streamingOverride = false
        let retryResult = await super.validate()
        streamingOverride = nil

        if let retryError = retryResult.error {
            // Non-streaming also failed — keep the original mismatch diagnostics unless
            // the retry error is clearly more actionable than a content-type mismatch.
            if !shouldPreferRetryError(retryError) {
                firstPassSnapshot.apply(to: retryResult)
            }
            return retryResult
        }

        // Non-streaming succeeded — `supportsStreamingToggle` was required to enter the retry path.
        enableStreaming = false
        logInfo("Non-streaming validation succeeded, streaming auto-disabled.")
        retryResult.validationMessage = I18nHelper
            .localizedString("service.configuration.validation_success.streaming_disabled")
        return retryResult
    }

    override func serviceChatMessageModels(_ chatQuery: ChatQueryParam) -> [Any] {
        var chatMessages: [OpenAIChatMessage] = []
        for message in chatMessageDicts(chatQuery) {
            if let role = openAIRole(for: message.role),
               let chat = OpenAIChatMessage(role: role, content: message.content) {
                chatMessages.append(chat)
            }
        }
        return chatMessages
    }

    override func fetchRemoteModelIDs() async throws -> [String] {
        let trimmedAPIKey = apiKey.trim()
        guard !trimmedAPIKey.isEmpty else {
            throw QueryError(type: .missingSecretKey, message: "API key is empty")
        }

        let data = try await fetchRemoteModelData(
            url: try remoteModelsURL(),
            headers: [
                .authorization(bearerToken: trimmedAPIKey),
                HTTPHeader(name: "api-key", value: trimmedAPIKey),
                .accept("application/json"),
            ]
        )

        guard let modelList = try? JSONDecoder().decode(OpenAIModelListResponse.self, from: data) else {
            throw QueryError(type: .api, message: "Invalid models response")
        }
        return normalizedRemoteModelIDs(modelList.data.map(\.id))
    }

    override func recognizeImage(_ imageURL: String, prompt: String) async throws -> String {
        let url = try resolvedRequestURL(from: validateChatStreamRequest())
        if usesResponsesAPI {
            return try await responsesImageText(imageURL, prompt: prompt, url: url, stream: false) { _ in }
        }
        return try await requestChatText(query: imageQuery(imageURL, prompt: prompt), url: url, apiKey: apiKey)
    }

    override func recognizeImage(
        _ imageURL: String, prompt: String, onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        guard usesStreamingTransport else { return try await recognizeImage(imageURL, prompt: prompt) }
        let url = try resolvedRequestURL(from: validateChatStreamRequest())
        if usesResponsesAPI {
            return try await responsesImageText(imageURL, prompt: prompt, url: url, stream: true, onDelta: onDelta)
        }
        let transport = OpenAIStreamTransport()
        let request = try transport.makeRequest(query: imageQuery(imageURL, prompt: prompt), url: url, apiKey: apiKey)
        return try await transport.stream(request: request) { result in
            if let delta = result.choices.first?.delta.content { onDelta(delta) }
        }
    }

    func openAIChatQuery(messages: [OpenAIChatMessage]) -> ChatQuery {
        ChatQuery(
            messages: messages,
            model: model,
            reasoningEffort: reasoningEffort
        )
    }

    // MARK: Stream Hooks

    /// Validates the current stream configuration and returns the provider endpoint.
    func validateChatStreamRequest() throws -> URL {
        guard let url = URL(string: endpoint), url.isValid else {
            throw QueryError(
                type: .parameter,
                message: "`\(serviceType().rawValue)` endpoint is invalid"
            )
        }

        if apiKeyRequirement().requiresKeyForRequest, apiKey.isEmpty {
            throw QueryError(type: .missingSecretKey, message: "API key is empty")
        }

        return url
    }

    /// Builds the OpenAI-compatible query used by both streaming and fallback transports.
    func makeChatQuery(messages: [OpenAIChatMessage]) -> ChatQuery {
        openAIChatQuery(messages: messages)
    }

    /// Sends a streaming query through the configured OpenAI-compatible transport.
    func performChatResultStream(
        query: ChatQuery,
        endpoint: URL,
        onResult: @escaping @Sendable (ChatStreamResult) -> ()
    ) async throws {
        try await OpenAIStreamTransport().stream(
            query: query,
            url: endpoint,
            apiKey: apiKey,
            onResult: onResult
        )
    }

    /// Lets specialized stream transports retain provider-specific error side effects.
    func handleChatStreamError(_: Error) async {}

    func requestChatText(query: ChatQuery, url: URL, apiKey: String) async throws -> String {
        let request = try makeNonStreamingChatRequest(query: query, url: url, apiKey: apiKey)
        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            if let apiError = try? JSONDecoder().decode(APIErrorResponse.self, from: data) {
                throw apiError
            }
            throw QueryError(
                type: .api,
                message: "HTTP \(http.statusCode)",
                errorDataMessage: String(data: data, encoding: .utf8)
            )
        }
        let chatResult = try JSONDecoder().decode(ChatResult.self, from: data)
        guard let content = chatResult.choices.first?.message.content, !content.isEmpty else {
            throw QueryError(type: .noResult)
        }
        return content
    }

    /// Chat Completions keeps an unrecognized endpoint unchanged.
    /// A stored `/responses` URL is swapped back when the custom service is set to Chat Completions.
    @nonobjc
    func resolvedRequestURL(from url: URL) -> URL {
        guard supportsAPITypePicker else {
            return url
        }
        return OpenAIEndpointAdapter().requestURL(endpoint: url, apiType: apiType)
    }

    @nonobjc
    func failedContentStream(error: Error) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: error)
        }
    }

    // MARK: Private

    /// Snapshot of first-pass validation context to avoid in-place mutation from `resetServiceResult()`.
    private struct ValidationResultSnapshot {
        // MARK: Lifecycle

        init(result: QueryResult) {
            self.error = result.error.map { error in
                QueryError(
                    type: error.type,
                    message: error.message,
                    errorDataMessage: error.errorDataMessage
                )
            }
            self.validationMessage = result.validationMessage
        }

        // MARK: Internal

        let error: QueryError?
        let validationMessage: String?

        func apply(to result: QueryResult) {
            result.error = error
            result.validationMessage = validationMessage
        }
    }

    /// Temporary override for streaming during validate retry. `nil` means use the persisted value.
    private var streamingOverride: Bool?

    private func imageQuery(_ imageURL: String, prompt: String) -> ChatQuery {
        let message: OpenAIChatMessage = .user(.init(content: .contentParts([
            .text(.init(text: prompt)),
            .image(.init(imageUrl: .init(url: imageURL, detail: nil))),
        ])))
        return makeChatQuery(messages: [message])
    }

    private func contentStream(
        messages: [OpenAIChatMessage]
    )
        -> AsyncThrowingStream<String, any Error> {
        do {
            let endpoint = try validateChatStreamRequest()
            let requestURL = resolvedRequestURL(from: endpoint)
            result.isStreamFinished = false

            let query = makeChatQuery(messages: messages)
            if usesStreamingTransport {
                return contentStream(for: query, endpoint: requestURL)
            }
            return nonStreamingTranslate(query: query, url: requestURL)
        } catch {
            return failedContentStream(error: error)
        }
    }

    private func contentStream(
        for query: ChatQuery,
        endpoint: URL
    )
        -> AsyncThrowingStream<String, any Error> {
        let taskControl = streamTaskControl

        return AsyncThrowingStream { continuation in
            let identifier = UUID()
            responsesNonStreamingControl.cancel()
            taskControl.begin(identifier: identifier)

            let task = Task {
                defer { taskControl.finish(identifier: identifier) }

                do {
                    try await self.performChatResultStream(query: query, endpoint: endpoint) { result in
                        if let content = result.choices.first?.delta.content {
                            continuation.yield(content)
                        }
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
                    await self.handleChatStreamError(error)
                    continuation.finish(throwing: error)
                }
            }
            taskControl.install(task, identifier: identifier)

            continuation.onTermination = { @Sendable _ in
                taskControl.cancel(identifier: identifier)
            }
        }
    }

    /// Whether the retry error should replace the original streaming mismatch diagnostics.
    private func shouldPreferRetryError(_ retryError: QueryError) -> Bool {
        let preferredTypes: [QueryError.ErrorType] = [
            .missingSecretKey,
            .parameter,
            .unsupportedLanguage,
            .unsupportedQueryType,
            .api,
            .timeout,
        ]
        return preferredTypes.contains(retryError.type)
    }

    private func openAIRole(for role: ChatMessage.ChatRole) -> OpenAIChatMessage.Role? {
        switch role {
        case .model:
            .assistant
        default:
            OpenAIChatMessage.Role(rawValue: role.rawValue)
        }
    }

    /// Perform a non-streaming chat completion, yielding the full response as a single chunk.
    private func nonStreamingTranslate(
        query: ChatQuery,
        url: URL
    )
        -> AsyncThrowingStream<String, Error> {
        let apiKey = apiKey

        return AsyncThrowingStream(String.self) { [weak self] continuation in
            guard let self else {
                continuation.finish(throwing: CancellationError())
                return
            }

            responsesNonStreamingControl.cancel()
            let task = Task {
                defer { self.nonStreamingTask = nil }

                do {
                    let content = try await self.requestChatText(query: query, url: url, apiKey: apiKey)
                    continuation.yield(content)
                    continuation.finish()
                } catch let urlError as URLError where urlError.code == .cancelled {
                    // Task cancellation often surfaces as URLError.cancelled from URLSession.
                    continuation.finish(throwing: CancellationError())
                } catch let nsError as NSError
                    where nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    continuation.finish(throwing: CancellationError())
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            nonStreamingTask = task
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    /// Builds the HTTP request for a non-streaming OpenAI-compatible chat completion.
    /// - Parameters:
    ///   - query: The chat completion query to encode.
    ///   - url: The provider endpoint URL.
    ///   - apiKey: The API token used by OpenAI-compatible providers.
    /// - Returns: A configured `URLRequest` ready for `URLSession`.
    private func makeNonStreamingChatRequest(
        query: ChatQuery,
        url: URL,
        apiKey: String
    ) throws
        -> URLRequest {
        var query = query
        query.stream = false

        var request = URLRequest(
            url: url, timeoutInterval: AppConstants.llmRequestTimeoutInterval
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue(apiKey, forHTTPHeaderField: "api-key")
        }
        request.httpBody = try JSONEncoder().encode(query)
        return request
    }

    private func remoteModelsURL() throws -> URL {
        if let remoteModelsEndpoint = remoteModelsEndpoint?.trim(), !remoteModelsEndpoint.isEmpty,
           let url = URL(string: remoteModelsEndpoint), url.isValid {
            return url
        }

        guard let endpointURL = URL(string: endpoint.trim()), endpointURL.isValid,
              var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
        else {
            throw QueryError(type: .parameter, message: "Endpoint is invalid")
        }

        var parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let lowercasedParts = parts.map { $0.lowercased() }

        if parts.isEmpty {
            parts = ["v1"]
        } else if Array(lowercasedParts.suffix(2)) == ["chat", "completions"] {
            parts.removeLast(2)
        } else if lowercasedParts.last == "completions" || lowercasedParts.last == "responses" {
            parts.removeLast()
        } else if lowercasedParts.last == "models" {
            parts.removeLast()
        }

        parts.append("models")
        components.fragment = nil
        components.percentEncodedPath = "/" + parts.joined(separator: "/")

        guard let url = components.url, url.isValid else {
            throw QueryError(type: .parameter, message: "Endpoint is invalid")
        }
        return url
    }
}

// MARK: - OpenAIModelListResponse

private struct OpenAIModelListResponse: Decodable {
    let data: [OpenAIModelItem]
}

// MARK: - OpenAIModelItem

private struct OpenAIModelItem: Decodable {
    let id: String
}

// MARK: - OpenAIStreamTaskControl

/// Coordinates one stream consumer task across cancellation callbacks.
/// Cancellation can precede task installation, and stale callbacks cannot clear a newer request.
final class OpenAIStreamTaskControl: @unchecked Sendable {
    // MARK: Internal

    func begin(identifier: UUID) {
        lock.lock()
        let previousTask = activeRequest?.task
        activeRequest = ActiveRequest(identifier: identifier, task: nil)
        lock.unlock()
        previousTask?.cancel()
    }

    func install(_ task: Task<(), Never>, identifier: UUID) {
        lock.lock()
        guard activeRequest?.identifier == identifier else {
            lock.unlock()
            task.cancel()
            return
        }
        activeRequest?.task = task
        lock.unlock()
    }

    func finish(identifier: UUID) {
        lock.lock()
        if activeRequest?.identifier == identifier {
            activeRequest = nil
        }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = activeRequest?.task
        activeRequest = nil
        lock.unlock()
        task?.cancel()
    }

    func cancel(identifier: UUID) {
        lock.lock()
        guard activeRequest?.identifier == identifier else {
            lock.unlock()
            return
        }
        let task = activeRequest?.task
        activeRequest = nil
        lock.unlock()
        task?.cancel()
    }

    // MARK: Private

    private struct ActiveRequest {
        let identifier: UUID
        var task: Task<(), Never>?
    }

    private let lock = NSLock()
    private var activeRequest: ActiveRequest?
}
