//
//  GitHubCopilotService.swift
//  Easydict
//
//  Created by tisfeng on 2026/09/27.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - GitHubCopilotError

/// Errors that can occur when invoking the GitHub Copilot CLI.
enum GitHubCopilotError: Error, LocalizedError, Equatable {
    case notInstalled
    case notLoggedIn
    case quotaExceeded(message: String?)
    case unexpectedToolUse
    case catalogUnavailable
    case modelUnavailable(message: String)
    case cliError(message: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return I18nHelper.localizedString("service.github_copilot.not_installed")
        case .notLoggedIn:
            return I18nHelper.localizedString("service.github_copilot.not_logged_in")
        case let .quotaExceeded(message):
            let base = I18nHelper.localizedString("service.github_copilot.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case .unexpectedToolUse:
            return I18nHelper.localizedString("service.github_copilot.unexpected_tool_use")
        case .catalogUnavailable:
            return I18nHelper.localizedString("service.github_copilot.catalog.unavailable")
        case let .modelUnavailable(message):
            return String(format: I18nHelper.localizedString("service.github_copilot.model_unavailable %@"), message)
        case let .cliError(message):
            return message
        }
    }
}

// MARK: - GitHubCopilotService

/// Translation service backed by the locally installed `copilot --acp --stdio` CLI.
final class GitHubCopilotService: CLIService {
    // MARK: Lifecycle

    deinit {
        cancelStream()
    }

    // MARK: Public

    public private(set) var tokenUsage: CLIACPUsage?

    public override func serviceType() -> ServiceType {
        .gitHubCopilot
    }

    public override func name() -> String {
        I18nHelper.localizedString("service.github_copilot.name")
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
        return requestStream(combinedPrompt, image: nil)
    }

    // MARK: Internal

    static let catalogStore = CLIModelCatalogStore(
        providerID: ServiceType.gitHubCopilot.rawValue,
        cacheURL: AppPathManager.current.cliModelCatalogURL(for: "github-copilot"),
        fallbackModels: [
            CLIModel(
                id: "gpt-6-luna",
                supportedReasoningEfforts: ["none"] + CLIReasoningEffort.fallbackEfforts,
                isDefault: true
            ),
        ],
        fetcher: {
            try await GitHubCopilotCatalogClient.fetchModelCatalog()
        },
        isEnabled: { CLIService.enabledServiceTypes().contains(.gitHubCopilot) }
    )

    override var idleLifetimeKey: Defaults.Key<CLIIdleLifetime> { .copilotIdleLifetime }

    override var idleMemoryEstimateMB: String { "60" }

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliNotInstalledKey: LocalizedStringResource { "service.github_copilot.not_installed" }

    override func recognizeImage(
        _ imageURL: String, prompt: String, onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> String {
        let image = try OCRImageInput(imageURL)
        return try await collectOCRText(requestStream(prompt, image: image), onDelta: onDelta)
    }

    override func detectCLIBinaryPath() -> String? {
        GitHubCopilotACPClient.detectBinaryPath()
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()

    private func requestStream(
        _ combinedPrompt: String, image: OCRImageInput?
    )
        -> AsyncThrowingStream<String, Error> {
        let selectedModel = model

        return streamBridge.makeStream(
            prepareNewRequest: {
                tokenUsage = nil
            },
            run: { [weak self] yield in
                guard let binaryPath = GitHubCopilotACPClient.detectBinaryPath() else {
                    throw GitHubCopilotError.notInstalled
                }
                try Task.checkCancellation()

                let environment = GitHubCopilotACPClient.resolveEnvironment()
                let capabilities = try GitHubCopilotACPClient.capabilities(
                    binary: binaryPath,
                    environment: environment
                )
                guard capabilities.supportsACP else {
                    throw GitHubCopilotError.cliError(
                        message: I18nHelper.localizedString("service.github_copilot.acp_unsupported")
                    )
                }
                try Task.checkCancellation()
                await self?.cliCatalogStore.ensureCacheLoaded()

                let effectiveModel = selectedModel.isEmpty
                    ? (GitHubCopilotACPClient.configuredDefaultModel(environment: environment) ?? "")
                    : selectedModel
                let selectedEffort = self?.resolvedCLIReasoningEffort(for: effectiveModel)

                return try await GitHubCopilotACPClient.shared.translate(
                    GitHubCopilotACPClient.TranslationRequest(
                        prompt: combinedPrompt,
                        image: image,
                        model: effectiveModel,
                        effort: selectedEffort,
                        binaryPath: binaryPath,
                        environment: environment,
                        isolationArguments: capabilities.isolationArguments
                    ),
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
