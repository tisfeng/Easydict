//
//  AntigravityCLIService.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - AntigravityCLIError

/// Errors that can occur when invoking the Antigravity (`agy`) CLI.
enum AntigravityCLIError: Error, LocalizedError, Equatable {
    case notInstalled
    case acpUnsupported
    case notLoggedIn
    case quotaExceeded(message: String?)
    case unexpectedToolUse
    case modelUnavailable(message: String)
    case cliError(message: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return String(localized: "service.antigravity_cli.not_installed")
        case .acpUnsupported:
            return String(localized: "service.antigravity_cli.acp_unsupported")
        case .notLoggedIn:
            return String(localized: "service.antigravity_cli.not_logged_in")
        case let .quotaExceeded(message):
            let base = String(localized: "service.antigravity_cli.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case .unexpectedToolUse:
            return String(localized: "service.antigravity_cli.unexpected_tool_use")
        case let .modelUnavailable(message):
            return String(format: String(localized: "service.antigravity_cli.model_unavailable %@"), message)
        case let .cliError(message):
            return message
        }
    }
}

// MARK: - AntigravityCLIService

/// Translation service backed by the locally installed `agy acp --stdio` CLI.
final class AntigravityCLIService: CLIService {
    // MARK: Lifecycle

    deinit {
        cancelStream()
    }

    // MARK: Public

    public private(set) var tokenUsage: CLIACPUsage?

    public override func serviceType() -> ServiceType {
        .antigravityCLI
    }

    public override func name() -> String {
        String(localized: "service.antigravity_cli.name")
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
        let savedEffort = Defaults[cliEffortDefaultsKey]

        return streamBridge.makeStream(
            prepareNewRequest: {
                tokenUsage = nil
            },
            run: { [weak self] yield in
                guard let binaryPath = AntigravityCLI.detectBinaryPath() else {
                    throw AntigravityCLIError.notInstalled
                }
                try Task.checkCancellation()

                let environment = AntigravityCLI.resolveEnvironment()
                guard try AntigravityCLI.supportsACP(binary: binaryPath, environment: environment) else {
                    throw AntigravityCLIError.acpUnsupported
                }
                try Task.checkCancellation()
                await self?.cliCatalogStore.ensureCacheLoaded()

                return try await AntigravityCLI.translate(
                    AntigravityCLI.TranslationRequest(
                        prompt: combinedPrompt,
                        model: selectedModel,
                        savedEffort: savedEffort,
                        binaryPath: binaryPath,
                        environment: environment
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

    // MARK: Internal

    static let catalogStore = CLIModelCatalogStore(
        providerID: ServiceType.antigravityCLI.rawValue,
        cacheURL: AppPathManager.current.cliModelCatalogURL(for: "antigravity-cli"),
        fallbackModels: [
            CLIModel(
                id: "gemini-4-hydrogen",
                supportedReasoningEfforts: ["low", "medium", "high", "xhigh"],
                isDefault: true,
                supportsImages: false
            ),
        ],
        fetcher: {
            try await AntigravityCLI.fetchModelCatalog()
        },
        isEnabled: {
            [QueryWindowType.main, .mini, .fixed].contains {
                LocalStorage.shared().enabledServiceTypeIDs($0).contains(ServiceType.antigravityCLI.rawValue)
            }
        }
    )

    override var idleLifetimeKey: Defaults.Key<CLIIdleLifetime> { .agyIdleLifetime }

    override var idleMemoryEstimateMB: String { "120–170" }

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliNotInstalledKey: String { "service.antigravity_cli.not_installed" }

    override func detectCLIBinaryPath() -> String? {
        AntigravityCLI.detectBinaryPath()
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()
}
