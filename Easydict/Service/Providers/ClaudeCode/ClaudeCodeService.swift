//
//  ClaudeCodeService.swift
//  Easydict
//
//  Created by choykarl on 2026/04/08.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - ClaudeCodeError

/// Errors that can occur when invoking the Claude Code CLI.
enum ClaudeCodeError: Error, LocalizedError, Equatable {
    case notInstalled
    case notLoggedIn
    case quotaExceeded(message: String?)
    case cliError(message: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return I18nHelper.localizedString("service.claude_code.not_installed")
        case .notLoggedIn:
            return I18nHelper.localizedString("service.claude_code.not_logged_in")
        case let .quotaExceeded(message):
            let base = I18nHelper.localizedString("service.claude_code.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case let .cliError(message):
            return String(format: I18nHelper.localizedString("service.claude_code.cli_error %@"), message)
        }
    }
}

// MARK: - ClaudeCodeService

/// Translation service backed by the locally installed `claude` CLI.
final class ClaudeCodeService: CLIService {
    // MARK: Lifecycle

    deinit {
        cancelStream()
    }

    // MARK: Public

    public private(set) var tokenUsage: CLITokenUsage?

    public override func serviceType() -> ServiceType {
        .claudeCode
    }

    public override func name() -> String {
        I18nHelper.localizedString("service.claude_code.name")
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
        let formatted = CLIStreamPrompt.splitSystemAndConversation(from: chatMessageDicts(chatQueryParam))
        return requestStream(formatted, image: nil)
    }

    // MARK: Internal

    static let catalogStore = CLIModelCatalogStore(
        providerID: ServiceType.claudeCode.rawValue,
        cacheURL: AppPathManager.current.cliModelCatalogURL(for: "claude-code"),
        fallbackModels: [
            CLIModel(
                id: "sonnet",
                supportedReasoningEfforts: CLIReasoningEffort.fallbackEfforts,
                isDefault: true
            ),
        ],
        fetcher: {
            try await ClaudeCodeRunner.fetchModelCatalog()
        },
        isEnabled: { CLIService.enabledServiceTypes().contains(.claudeCode) }
    )

    override var idleLifetimeKey: Defaults.Key<CLIIdleLifetime> { .claudeIdleLifetime }

    override var idleMemoryEstimateMB: String { "40" }

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliNotInstalledKey: LocalizedStringResource { "service.claude_code.not_installed" }

    override func recognizeImage(
        _ imageURL: String, prompt: String, onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        let image = try OCRImageInput(imageURL)
        return try await collectOCRText(requestStream((nil, prompt), image: image), onDelta: onDelta)
    }

    override func detectCLIBinaryPath() -> String? {
        ClaudeCodeRunner.detectBinaryPath()
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()

    private func requestStream(
        _ formatted: (systemPrompt: String?, conversationPrompt: String), image: OCRImageInput?
    )
        -> AsyncThrowingStream<String, Error> {
        let selectedModel = model

        return streamBridge.makeStream(
            prepareNewRequest: {
                tokenUsage = nil
            },
            run: { [weak self] yield in
                await self?.cliCatalogStore.ensureCacheLoaded()
                let initialEnv = ClaudeCodeRunner.resolveExecutionEnvironment()
                let effectiveModel = selectedModel.isEmpty
                    ? (initialEnv.defaultModel ?? "")
                    : selectedModel
                let selectedEffort = self?.resolvedCLIReasoningEffort(for: effectiveModel)

                var executionEnv = initialEnv
                if let selectedEffort, !selectedEffort.isEmpty {
                    var updated = initialEnv.environment
                    updated["CLAUDE_CODE_EFFORT_LEVEL"] = selectedEffort
                    executionEnv = ClaudeCodeRunner.ExecutionEnvironment(
                        environment: updated,
                        defaultModel: initialEnv.defaultModel
                    )
                }

                return try await ClaudeCodeRunner.run(
                    prompt: formatted,
                    image: image,
                    model: selectedModel,
                    speed: self?.resolvedCLIResponseSpeed(for: effectiveModel) ?? .automatic,
                    execution: executionEnv,
                    onDelta: yield
                )
            },
            onCancel: {},
            onUsage: { [weak self] usage in
                self?.tokenUsage = usage
            }
        )
    }
}
