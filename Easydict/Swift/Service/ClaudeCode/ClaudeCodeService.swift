//
//  ClaudeCodeService.swift
//  Easydict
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
            return String(localized: "service.claude_code.not_installed")
        case .notLoggedIn:
            return String(localized: "service.claude_code.not_logged_in")
        case let .quotaExceeded(message):
            let base = String(localized: "service.claude_code.quota_exceeded")
            if let message, !message.isEmpty {
                return "\(base)\n\(message)"
            }
            return base
        case let .cliError(message):
            return String(format: String(localized: "service.claude_code.cli_error %@"), message)
        }
    }
}

// MARK: - ClaudeCodeService

/// Translation service backed by the locally installed `claude` CLI.
@objc(EZClaudeCodeService)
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
        String(localized: "service.claude_code.name")
    }

    public override func cancelStream() {
        streamBridge.invalidate()
        let activeRunner = runnerLock.withLock { () -> ClaudeCodeRunner? in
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

        let messages = chatMessageDicts(chatQueryParam)
        let formatted = CLIStreamPrompt.splitSystemAndConversation(from: messages)
        let selectedModel = model
        let effectiveModelForEffort = selectedModel.isEmpty
            ? (ClaudeCodeRunner.resolvedDefaultModel(environment: ClaudeCodeRunner.buildProcessEnvironment()) ?? "")
            : selectedModel
        let selectedEffort = resolvedCLIReasoningEffort(for: effectiveModelForEffort)
        let currentRunner = ClaudeCodeRunner()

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
                    prompt: formatted.conversationPrompt,
                    systemPrompt: formatted.systemPrompt,
                    model: selectedModel,
                    effort: selectedEffort,
                    onDelta: yield
                )
                #if AGENT_CLI_DEBUG
                if let usage {
                    CLIDebugLogCenter.shared.post(
                        "[USAGE] in \(usage.inputTokens) · cache-write \(usage.cacheCreationInputTokens) · "
                            + "cache-read \(usage.cacheReadInputTokens) · out \(usage.outputTokens)\n",
                        channelID: ClaudeCodeRunner.debugChannel.id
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
        providerID: ServiceType.claudeCode.rawValue,
        cacheURL: AppPathManager.current.cliModelCatalogURL(for: "claude-code"),
        fallbackModels: [
            CLIModel(
                id: "sonnet",
                displayName: "Sonnet",
                supportedReasoningEfforts: CLIReasoningEffort.fallbackEfforts
            ),
            CLIModel(
                id: "haiku",
                displayName: "Haiku",
                supportedReasoningEfforts: CLIReasoningEffort.fallbackEfforts
            ),
            CLIModel(
                id: "opus",
                displayName: "Opus",
                supportedReasoningEfforts: CLIReasoningEffort.fallbackEfforts
            ),
        ],
        fetcher: {
            try await ClaudeCodeRunner.fetchModelCatalog()
        },
        isEnabled: {
            [EZWindowType.main, .mini, .fixed].contains {
                LocalStorage.shared().enabledServiceTypeIDs($0).contains(ServiceType.claudeCode.rawValue)
            }
        }
    )

    override var cliCatalogStore: CLIModelCatalogStore { Self.catalogStore }

    override var cliNotInstalledKey: String { "service.claude_code.not_installed" }

    override var cliDebugChannel: CLIDebugChannel? { ClaudeCodeRunner.debugChannel }

    override var cliDebugButtonTitleKey: String? { "service.claude_code.debug_log.show_window" }

    override func detectCLIBinaryPath() -> String? {
        ClaudeCodeRunner.detectBinaryPath()
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()
    private let runnerLock = NSLock()
    private var runner: ClaudeCodeRunner?
}
