//
//  GitHubCopilotService.swift
//  Easydict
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
            return String(localized: "service.github_copilot.not_installed")
        case .notLoggedIn:
            return String(localized: "service.github_copilot.not_logged_in")
        case let .quotaExceeded(message):
            let base = String(localized: "service.github_copilot.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case .unexpectedToolUse:
            return String(localized: "service.github_copilot.unexpected_tool_use")
        case .catalogUnavailable:
            return String(localized: "service.github_copilot.catalog.unavailable")
        case let .modelUnavailable(message):
            return String(format: String(localized: "service.github_copilot.model_unavailable %@"), message)
        case let .cliError(message):
            return message
        }
    }
}

// MARK: - GitHubCopilotService

/// Translation service backed by the locally installed `copilot` CLI (persistent ACP with `-p` fallback).
@objc(EZGitHubCopilotService)
final class GitHubCopilotService: CLIService {
    // MARK: Lifecycle

    deinit {
        cancelStream()
    }

    // MARK: Public

    public private(set) var tokenUsage: GitHubCopilotUsage?

    public override func serviceType() -> ServiceType {
        .gitHubCopilot
    }

    public override func name() -> String {
        String(localized: "service.github_copilot.name")
    }

    public override func cancelStream() {
        streamBridge.invalidate()
        let activeRunner = runnerLock.withLock { () -> GitHubCopilotRunner? in
            defer { runner = nil }
            return runner
        }
        activeRunner?.cancel()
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
        let currentRunner = GitHubCopilotRunner()
        let selectedModel = model
        let effectiveModelForEffort = selectedModel.isEmpty
            ? (GitHubCopilotRunner.configuredDefaultModel(environment: GitHubCopilotRunner.resolveEnvironment()) ?? "")
            : selectedModel
        let selectedEffort = resolvedCLIReasoningEffort(for: effectiveModelForEffort)

        return streamBridge.makeStream(
            cancelPrevious: {
                cancelStream()
                runnerLock.withLock { runner = currentRunner }
            },
            prepareNewRequest: {
                tokenUsage = nil
            },
            run: { yield in
                let usage = try await currentRunner.run(
                    prompt: combinedPrompt,
                    model: selectedModel,
                    effort: selectedEffort,
                    onDelta: yield
                )
                #if AGENT_CLI_DEBUG
                if let usage {
                    var parts: [String] = []
                    if let premium = usage.premiumRequests {
                        parts.append("premium-requests \(premium)")
                    }
                    if let input = usage.inputTokens, let output = usage.outputTokens {
                        parts.append("tokens in=\(input) out=\(output)")
                    }
                    if let apiMs = usage.apiDurationMs {
                        parts.append("api \(apiMs)ms")
                    }
                    parts.append("session \(usage.sessionDurationMs)ms")
                    CLIDebugLogCenter.shared.post(
                        "[USAGE] " + parts.joined(separator: " · ") + "\n",
                        channelID: GitHubCopilotRunner.debugChannel.id
                    )
                }
                #endif
                return usage
            },
            onCancel: {
                currentRunner.cancel()
            },
            onUsage: { [weak self] usage in
                self?.tokenUsage = usage
            }
        )
    }

    // MARK: Internal

    static let catalogStore = CLIModelCatalogStore(
        providerID: ServiceType.gitHubCopilot.rawValue,
        cacheURL: AppPathManager.current.cliModelCatalogURL(for: "github-copilot"),
        fallbackModels: [
            CLIModel(
                id: "gpt-6-luna",
                displayName: "GPT-6 Luna",
                supportedReasoningEfforts: ["none"] + CLIReasoningEffort.fallbackEfforts
            ),
            CLIModel(
                id: "claude-haiku-4.5",
                displayName: "Claude Haiku 4.5"
            ),
            CLIModel(
                id: "claude-sonnet-4.6",
                displayName: "Claude Sonnet 4.6",
                supportedReasoningEfforts: CLIReasoningEffort.fallbackEfforts
            ),
        ],
        fetcher: {
            try await GitHubCopilotCatalogClient.fetchModelCatalog()
        },
        isEnabled: {
            [EZWindowType.main, .mini, .fixed].contains {
                LocalStorage.shared().enabledServiceTypeIDs($0).contains(ServiceType.gitHubCopilot.rawValue)
            }
        }
    )

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliNotInstalledKey: String { "service.github_copilot.not_installed" }

    override var cliDebugChannel: CLIDebugChannel? { GitHubCopilotRunner.debugChannel }

    override var cliDebugButtonTitleKey: String? { "service.github_copilot.debug_log.show_window" }

    override func detectCLIBinaryPath() -> String? {
        GitHubCopilotRunner.detectBinaryPath()
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()
    private let runnerLock = NSLock()
    private var runner: GitHubCopilotRunner?
}
