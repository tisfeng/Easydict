//
//  OllamaService.swift
//  Easydict
//
//  Created by tisfeng on 2024/7/5.
//  Copyright © 2024 izual. All rights reserved.
//

import Alamofire
import Defaults
import Foundation
import OpenAI

// MARK: - OllamaService

class OllamaService: BaseOpenAIService {
    // MARK: Lifecycle

    required init() {
        super.init()

        Task {
            do {
                let models = try await localModels()
                self.ollamaModels = models.models.map(\.name)
                logInfo("ollama models: \(ollamaModels)")
            } catch {
                logError("Fetch Ollama models failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Public

    public override func name() -> String {
        NSLocalizedString("ollama_translate", comment: "")
    }

    public override func serviceType() -> ServiceType {
        .ollama
    }

    // MARK: Internal

    override var defaultEndpoint: String {
        "http://localhost:11434/v1/chat/completions"
    }

    override var defaultModels: [String] {
        ollamaModels
    }

    override var observeKeys: [Defaults.Key<String>] {
        [supportedModelsKey]
    }

    /// Thinking models such as Qwen3 reason by default when the request omits
    /// `reasoning_effort`, which can add tens of seconds to a dictionary lookup.
    override var supportsReasoningEffort: Bool {
        true
    }

    /// `off` sends `none`, which disables thinking on current Ollama. Enabled
    /// levels are only valid for models with the `thinking` capability.
    ///
    /// Some combinations are rejected with HTTP 400: an enabled level on a model
    /// without thinking (Llama 3.2), `max` before Ollama added it (0.20.0), or
    /// any string level before `none` existed (0.12.0). The first such request
    /// is retried once without the field, and the combination is then omitted
    /// for the rest of the session, so earlier setups keep translating.
    @nonobjc
    override var reasoningEffort: ChatQuery.ReasoningEffort? {
        let requested: ChatQuery.ReasoningEffort = switch configuredReasoningEffort {
        case .off:
            .none
        case .high:
            .high
        case .max:
            .customValue(ReasoningEffort.max.rawValue)
        }

        // Requests go to `URL(string: endpoint)`, so the key spells the endpoint the same way.
        let requestEndpoint = URL(string: endpoint)?.absoluteString ?? endpoint
        let key = Self.reasoningEffortFallbackKey(endpoint: requestEndpoint, model: model, effort: requested)
        return Self.reasoningEffortFallbacks.contains(key) ? nil : requested
    }

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .none
    }

    override func configurationListItems() -> Any {
        StreamConfigurationView(
            service: self,
            showAPIKeySection: false
        )
    }

    override func fetchRemoteModelIDs() async throws -> [String] {
        let models = try await localModels()
        return normalizedRemoteModelIDs(models.models.map(\.name))
    }

    @nonobjc
    override func performChatResultStream(
        query: ChatQuery,
        endpoint: URL,
        onResult: @escaping @Sendable (ChatStreamResult) -> ()
    ) async throws {
        let delivery = StreamDeliveryFlag()
        do {
            try await super.performChatResultStream(query: query, endpoint: endpoint) { result in
                delivery.markDelivered()
                onResult(result)
            }
        } catch {
            // Retry only before any text is shown, so a retried answer is never appended to a partial one.
            guard !delivery.isDelivered,
                  let retryQuery = reasoningEffortFallbackQuery(for: query, endpoint: endpoint, after: error)
            else {
                throw error
            }
            try await super.performChatResultStream(query: retryQuery, endpoint: endpoint, onResult: onResult)
        }
    }

    override func requestChatText(query: ChatQuery, url: URL, apiKey: String) async throws -> String {
        do {
            return try await super.requestChatText(query: query, url: url, apiKey: apiKey)
        } catch {
            guard let retryQuery = reasoningEffortFallbackQuery(for: query, endpoint: url, after: error) else {
                throw error
            }
            return try await super.requestChatText(query: retryQuery, url: url, apiKey: apiKey)
        }
    }

    // MARK: Private

    /// Records whether a stream has delivered any result to the caller.
    private final class StreamDeliveryFlag: @unchecked Sendable {
        // MARK: Internal

        var isDelivered: Bool {
            lock.withLock { delivered }
        }

        func markDelivered() {
            lock.withLock { delivered = true }
        }

        // MARK: Private

        private let lock = NSLock()
        private var delivered = false
    }

    /// Endpoint, model and value combinations that Ollama rejected in this session.
    private final class ReasoningEffortFallbacks: @unchecked Sendable {
        // MARK: Internal

        func contains(_ key: String) -> Bool {
            lock.withLock { keys.contains(key) }
        }

        func insert(_ key: String) {
            lock.withLock { _ = keys.insert(key) }
        }

        // MARK: Private

        private let lock = NSLock()
        private var keys: Set<String> = []
    }

    private static let unsupportedReasoningEffortMarkers = [
        "does not support thinking",
        "invalid reasoning value",
        "think value",
    ]

    private static let reasoningEffortFallbacks = ReasoningEffortFallbacks()

    private var ollamaModels = [""]

    /// The `reasoning_effort` string Ollama receives for `effort`.
    private static func requestValue(for effort: ChatQuery.ReasoningEffort) -> String {
        switch effort {
        case .none:
            "none"
        case .minimal:
            "minimal"
        case .low:
            "low"
        case .medium:
            "medium"
        case .high:
            "high"
        case let .customValue(value):
            value
        }
    }

    private static func reasoningEffortFallbackKey(
        endpoint: String,
        model: String,
        effort: ChatQuery.ReasoningEffort
    )
        -> String {
        [endpoint, model, requestValue(for: effort)].joined(separator: "\n")
    }

    /// Returns `true` when Ollama rejected the request because of its `reasoning_effort` value.
    ///
    /// The messages come from Ollama's OpenAI-compatible API, for example
    /// `"llama3.2" does not support thinking`, `invalid reasoning value: 'max'`
    /// and `think value "none" is not supported for this model`.
    private static func isUnsupportedReasoningEffortError(_ error: Error) -> Bool {
        let message: String
        if let apiError = error as? APIErrorResponse {
            message = apiError.error.message
        } else if let queryError = error as? QueryError {
            message = [queryError.message, queryError.errorDataMessage].compactMap { $0 }.joined(separator: " ")
        } else {
            message = error.localizedDescription
        }

        let lowercased = message.lowercased()
        return unsupportedReasoningEffortMarkers.contains { lowercased.contains($0) }
    }

    /// Builds the same request without `reasoning_effort` when Ollama rejected its value,
    /// and remembers the combination so later requests omit the field straight away.
    ///
    /// The combination comes from the rejected request, not from the current settings, which
    /// may have changed while the request was in flight.
    private func reasoningEffortFallbackQuery(
        for query: ChatQuery,
        endpoint: URL,
        after error: Error
    )
        -> ChatQuery? {
        guard let effort = query.reasoningEffort, Self.isUnsupportedReasoningEffortError(error) else {
            return nil
        }

        Self.reasoningEffortFallbacks.insert(
            Self.reasoningEffortFallbackKey(endpoint: endpoint.absoluteString, model: query.model, effort: effort)
        )
        logInfo(
            "Ollama rejected reasoning_effort for \(query.model), retrying without it: \(error.localizedDescription)"
        )

        // Ollama queries carry only messages, model and reasoning effort (see `openAIChatQuery`).
        return ChatQuery(messages: query.messages, model: query.model)
    }

    /// Get Ollama modles https://github.com/ollama/ollama/blob/main/docs/api.md#list-local-models
    private func localModels() async throws -> OllamaModels {
        // endpoint is http://localhost:11434/v1/chat/completions, we need url http://localhost:11434/api/tags
        let endpointURL = URL(string: endpoint.trim())
        guard let endpointURL, let trueBaseURL = endpointURL.rootURL else {
            throw QueryError(
                type: .parameter, message: "`\(serviceType().rawValue)` endpoint is invalid"
            )
        }

        let modelsURL = trueBaseURL.appending(path: "api/tags", directoryHint: .notDirectory)
        let data = try await fetchRemoteModelData(url: modelsURL)
        return try JSONDecoder().decode(OllamaModels.self, from: data)
    }
}
