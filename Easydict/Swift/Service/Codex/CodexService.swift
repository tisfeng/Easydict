//
//  CodexService.swift
//  Easydict
//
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
            return String(localized: "service.codex_cli.not_installed")
        case .notLoggedIn:
            return String(localized: "service.codex_cli.not_logged_in")
        case .authenticationFailed:
            return String(localized: "service.codex_cli.authentication_failed")
        case .keychainUnavailable:
            return String(localized: "service.codex_cli.keychain_unavailable")
        case .isolationFailed:
            return String(localized: "service.codex_cli.isolation_failed")
        case .timeout:
            return String(localized: "service.codex_cli.timeout")
        case .invalidResponse:
            return String(localized: "service.codex_cli.invalid_response")
        case .unavailableImageModel:
            return String(localized: "service.codex_cli.image_model_unavailable")
        case let .quotaExceeded(message):
            let base = String(localized: "service.codex_cli.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case let .cliError(message):
            return String(format: String(localized: "service.codex_cli.cli_error %@"), message)
        }
    }
}

// MARK: - CodexIdleLifetime

enum CodexIdleLifetime: Int, Defaults.Serializable {
    case oneHour = 3600
    case sixHours = 21600
    case forever = 0
}

extension Defaults.Keys {
    static let codexIdleLifetime = Key<CodexIdleLifetime>("codexIdleLifetime", default: .oneHour)
}

// MARK: - CodexService

/// Translation and OCR service backed by the local `codex app-server` CLI.
@objc(EZCodexCLIService)
final class CodexService: CLIService {
    // MARK: Lifecycle

    deinit {
        cancelStream()
    }

    // MARK: Public

    public private(set) var tokenUsage: CodexTokenUsage?

    public override func supportsOCR() -> Bool { true }

    public override func serviceType() -> ServiceType {
        .codexCLI
    }

    public override func name() -> String {
        String(localized: "service.codex_cli.name")
    }

    public override func cancelStream() {
        streamBridge.invalidate()
    }

    public override func contentStreamTranslate(
        _ text: String,
        from: Language,
        to: Language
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
        isEnabled: { isEnabledInAnyWindow }
    )

    /// The process is shared across all windows and service identifiers.
    static var isEnabledInAnyWindow: Bool {
        [EZWindowType.fixed, .mini, .main].contains { window in
            LocalStorage.shared().enabledServiceTypeIDs(window).contains {
                ServiceIdentifier($0).serviceType == .codexCLI
            }
        }
    }

    // Fast responses can finish within one 300 ms refresh after a display formula closes.
    override var streamUpdateInterval: TimeInterval { 0.08 }

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliEffortDefaultsKey: Defaults.Key<String> {
        serviceDefaultsKey(.reasoningEffort, defaultValue: "")
    }

    override var cliNotInstalledKey: String { "service.codex_cli.not_installed" }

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
    static func updateRuntime() {
        let model = isEnabledInAnyWindow ? CodexService().model : nil
        let lifetime = Defaults[.codexIdleLifetime]
        Task { await CodexAppServer.shared.configure(model: model, lifetime: lifetime) }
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
