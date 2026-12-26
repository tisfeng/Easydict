//
//  CodexService.swift
//  Easydict
//
//  Created by tisfeng on 2026/11/12.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - CodexError

/// Errors from the Codex CLI service and its shared App Server.
enum CodexError: Error, LocalizedError, Equatable {
    case notInstalled
    case notLoggedIn
    case authenticationFailed
    case keychainUnavailable
    case isolationFailed
    case timeout
    case invalidResponse
    case unavailableImageModel
    case quotaExceeded(message: String?)
    case cliError(message: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return I18nHelper.localizedString("service.codex_cli.not_installed")
        case .notLoggedIn:
            return I18nHelper.localizedString("service.codex_cli.not_logged_in")
        case .authenticationFailed:
            return I18nHelper.localizedString("service.codex_cli.authentication_failed")
        case .keychainUnavailable:
            return I18nHelper.localizedString("service.codex_cli.keychain_unavailable")
        case .isolationFailed:
            return I18nHelper.localizedString("service.codex_cli.isolation_failed")
        case .timeout:
            return I18nHelper.localizedString("service.codex_cli.timeout")
        case .invalidResponse:
            return I18nHelper.localizedString("service.codex_cli.invalid_response")
        case .unavailableImageModel:
            return I18nHelper.localizedString("service.codex_cli.image_model_unavailable")
        case let .quotaExceeded(message):
            let base = I18nHelper.localizedString("service.codex_cli.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case let .cliError(message):
            return String(format: I18nHelper.localizedString("service.codex_cli.cli_error %@"), message)
        }
    }

    static func translationError(_ message: String?) -> CodexError {
        guard let message = message?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty
        else { return .invalidResponse }
        let lowercased = message.lowercased()
        if lowercased.contains("keyring") || lowercased.contains("keychain") {
            return .keychainUnavailable
        }
        if lowercased.contains("not signed in") || lowercased.contains("not logged in")
            || lowercased.contains("please run `codex login`") || lowercased.contains("please run codex login") {
            return .notLoggedIn
        }
        if lowercased.contains("authentication_failed") || lowercased.contains("authentication failed")
            || lowercased.contains("unauthorized") || lowercased.contains("not authenticated")
            || lowercased.contains("openai_api_key") || lowercased.contains("invalid api key")
            || lowercased.contains("401") {
            return .authenticationFailed
        }
        if lowercased.contains("rate limit") || lowercased.contains("quota")
            || lowercased.contains("usage limit") || lowercased.contains("insufficient_quota")
            || lowercased.contains("insufficient quota") || lowercased.contains("credit")
            || lowercased.contains("429") {
            return .quotaExceeded(message: message)
        }
        if lowercased.contains("image") || lowercased.contains("multimodal"),
           lowercased.contains("not support") || lowercased.contains("unsupported") {
            return .unavailableImageModel
        }
        return .cliError(message: message)
    }
}

// MARK: - CodexTokenUsage

/// Token usage and elapsed time for a Codex request.
struct CodexTokenUsage {
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningOutputTokens: Int
    let durationMs: Int
}

extension CodexTokenUsage {
    init?(appServerNotification params: [String: Any], durationMs: Int) {
        guard let tokenUsage = params["tokenUsage"] as? [String: Any],
              let last = tokenUsage["last"] as? [String: Any]
        else { return nil }
        self.init(
            inputTokens: (last["inputTokens"] as? NSNumber)?.intValue ?? 0,
            cachedInputTokens: (last["cachedInputTokens"] as? NSNumber)?.intValue ?? 0,
            outputTokens: (last["outputTokens"] as? NSNumber)?.intValue ?? 0,
            reasoningOutputTokens: (last["reasoningOutputTokens"] as? NSNumber)?.intValue ?? 0,
            durationMs: durationMs
        )
    }
}

// MARK: - CodexService

/// Translation and OCR service backed by the local `codex app-server` CLI.
final class CodexService: CLIService {
    // MARK: Lifecycle

    deinit {
        cancelStream()
    }

    // MARK: Public

    public private(set) var tokenUsage: CodexTokenUsage?

    public override func serviceType() -> ServiceType {
        .codexCLI
    }

    public override func name() -> String {
        I18nHelper.localizedString("service.codex_cli.name")
    }

    public override func cancelStream() {
        streamBridge.invalidate()
    }

    public override func contentStreamTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> AsyncThrowingStream<String, Error> {
        let queryType = queryType(text: text, from: from, to: to)
        let chatQueryParam = ChatQueryParam(
            text: text,
            sourceLanguage: from,
            targetLanguage: to,
            queryType: queryType,
            enableSystemPrompt: true
        )

        let combinedPrompt = CLIStreamPrompt.combinedRolePrefixed(from: chatMessageDicts(chatQueryParam))
        let selectedModel = model
        let requestID = UUID()

        return streamBridge.makeStream(
            prepareNewRequest: {
                tokenUsage = nil
            },
            run: { [weak self] yield in
                await self?.cliCatalogStore.ensureCacheLoaded()
                let selectedEffort = self?.resolvedCLIReasoningEffort(for: selectedModel)
                let response = try await CodexAppServer.shared.translate(
                    CodexAppServer.TranslationRequest(
                        identifier: requestID,
                        prompt: combinedPrompt,
                        model: selectedModel,
                        effort: selectedEffort,
                        speed: self?.resolvedCLIResponseSpeed(for: selectedModel) ?? .automatic,
                        deltaReceived: yield
                    )
                )
                return response.usage
            },
            onCancel: {
                Task { await CodexAppServer.shared.cancel(requestID) }
            },
            onUsage: { [weak self] usage in
                self?.tokenUsage = usage
            }
        )
    }

    // MARK: Internal

    static let catalogStore = CLIModelCatalogStore(
        providerID: ServiceType.codexCLI.rawValue,
        cacheURL: AppPathManager.current.cliModelCatalogURL(for: "codex"),
        fallbackModels: [
            CLIModel(
                id: "gpt-6.2-sol",
                supportedReasoningEfforts: CLIReasoningEffort.fallbackEfforts,
                isDefault: true
            ),
        ],
        fetcher: {
            try await CodexAppServer.shared.fetchModelCatalog()
        },
        isEnabled: { CLIService.enabledServiceTypes().contains(.codexCLI) }
    )

    override var idleLifetimeKey: Defaults.Key<CLIIdleLifetime> { .codexIdleLifetime }

    override var idleMemoryEstimateMB: String { "50" }

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliNotInstalledKey: LocalizedStringResource { "service.codex_cli.not_installed" }

    override func detectCLIBinaryPath() -> String? {
        CodexCLIInstallation.detectBinaryPath()
    }

    override func recognizeImage(_ imageURL: String, prompt: String) async throws -> String {
        try await recognizeImage(imageURL, prompt: prompt, onDelta: { _ in })
    }

    override func recognizeImage(
        _ imageURL: String,
        prompt: String,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        try await recognizeImage(imageURL, prompt: prompt, outputSchema: nil, onDelta: onDelta)
    }

    override func recognizeJSONImage(
        _ imageURL: String,
        prompt: String,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        let schema: [String: Any] = [
            "type": "object",
            "properties": ["original": ["type": "string"], "translation": ["type": "string"]],
            "required": ["original", "translation"],
            "additionalProperties": false,
        ]
        return try await recognizeImage(imageURL, prompt: prompt, outputSchema: schema, onDelta: onDelta)
    }

    @MainActor
    static func updateRuntime(enabled: Bool, revision: Int) {
        let model = enabled ? CodexService().model : nil
        let lifetime = Defaults[.codexIdleLifetime]
        Task { await CodexAppServer.shared.configure(model: model, lifetime: lifetime, revision: revision) }
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()

    private func recognizeImage(
        _ imageURL: String,
        prompt: String,
        outputSchema: [String: Any]?,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        let requestID = UUID()
        let selectedModel = model
        await cliCatalogStore.ensureCacheLoaded()
        let selectedEffort = resolvedCLIReasoningEffort(for: selectedModel)
        return try await withTaskCancellationHandler {
            let response = try await CodexAppServer.shared.translate(
                CodexAppServer.TranslationRequest(
                    identifier: requestID,
                    prompt: prompt,
                    model: selectedModel,
                    effort: selectedEffort,
                    speed: resolvedCLIResponseSpeed(for: selectedModel),
                    imageURL: imageURL,
                    outputSchema: outputSchema,
                    deltaReceived: onDelta
                )
            )
            try Task.checkCancellation()
            tokenUsage = response.usage
            return response.text
        } onCancel: {
            Task { await CodexAppServer.shared.cancel(requestID) }
        }
    }
}
