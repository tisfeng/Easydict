//
//  ClaudeCodeService.swift
//  Easydict
//
//  Created by Karl on 2026/04/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - ClaudeCodeService

/// A translation service that delegates to the locally installed `claude` CLI tool.
///
/// Each translation spawns a fresh `claude -p` subprocess, so there is no
/// cross-query conversation state. The service overrides `contentStreamTranslate`
/// to slot into the `StreamService` pipeline — all accumulation, throttling,
/// and result management are handled by the base class.
@objc(EZClaudeCodeService)
final class ClaudeCodeService: StreamService {
    // MARK: Lifecycle

    required init() {
        super.init()
        migrateLegacyEmptyModelIfNeeded()
    }

    // MARK: Public

    /// Claude Code has no API key, endpoint, or model fields to observe.
    ///
    /// Returning an empty array prevents `ServiceValidationViewModel` from treating
    /// empty key/endpoint/model values as "missing input", which would permanently
    /// disable the Validate button in the settings UI.
    public override var observeKeys: [Defaults.Key<String>] {
        []
    }

    /// Token usage from the most recent completed translation.
    ///
    /// Populated after the stream finishes. `nil` if no translation has completed yet
    /// or the last request was cancelled / rate-limited before any tokens were consumed.
    public private(set) var tokenUsage: CLITokenUsage?

    public override func serviceType() -> ServiceType {
        .claudeCode
    }

    public override func name() -> String {
        String(localized: "service.claude_code.name")
    }

    public override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .agentCLI
    }

    public override func cancelStream() {
        streamBridge.invalidate()
        runner?.cancel()
        runner = nil
    }

    public override func configurationListItems() -> Any? {
        ClaudeCodeServiceConfigurationView(service: self)
    }

    /// Spawns `claude -p` and streams its stdout as text delta chunks.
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

        // Separate system instructions for `--system-prompt` so Claude Code's
        // large default tool/agent prompt is replaced.
        let messages = chatMessageDicts(chatQueryParam)
        let formatted = CLIStreamPrompt.splitSystemAndConversation(from: messages)

        let selectedModel = Defaults[modelKey]
        let selectedEffort = Defaults[effortKey].cliValue
        let currentRunner = ClaudeCodeRunner()

        return streamBridge.makeStream(
            cancelPrevious: {
                cancelStream()
                runner = currentRunner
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
                    // Route usage stats to the debug window only — not into the
                    // translation stream, which would corrupt displayed text and auto-copy.
                    CLIDebugLogCenter.shared.post(
                        "[USAGE] in \(usage.inputTokens) · cache-write \(usage.cacheCreationInputTokens) · cache-read \(usage.cacheReadInputTokens) · out \(usage.outputTokens)\n",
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

    /// Default for the inherited `modelKey`, which stores the user's model override
    /// edited in the configuration view. `sonnet` preserves the historical behaviour
    /// of forcing a fast, capable model; clearing the field falls back to the CLI default.
    override var defaultModels: [String] {
        [ClaudeCodeRunner.defaultModel]
    }

    /// Claude Code accepts aliases and full model identifiers as free-form input.
    /// It must not participate in the base class's model-list synchronization.
    override var synchronizesModelWithSupportedModels: Bool {
        false
    }

    /// Free-form model override without the base class's valid-model coercion.
    override var model: String {
        get { Defaults[modelKey] }
        set { Defaults[modelKey] = newValue }
    }

    /// Stored effort override. `.default` means "do not pass `--effort`"; other
    /// cases map to the CLI's accepted levels (`low`…`max`).
    var effortKey: Defaults.Key<ClaudeCodeEffort> {
        serviceDefaultsKey(.cliEffort, defaultValue: .default)
    }

    /// Tracks whether `migrateLegacyEmptyModelIfNeeded` has run for this service's
    /// model key, so a deliberate post-migration clear is left untouched.
    var modelMigratedKey: Defaults.Key<Bool> {
        .init("\(modelKey.name)LegacyEmptyMigrated", default: false)
    }

    // MARK: Private

    private let streamBridge = CLIStreamBridge()
    private var runner: ClaudeCodeRunner?

    /// One-time migration for users whose stored model was persisted as an empty
    /// string before model switching shipped.
    private func migrateLegacyEmptyModelIfNeeded() {
        guard !Defaults[modelMigratedKey] else { return }
        Defaults[modelMigratedKey] = true
        if Defaults[modelKey].isEmpty {
            Defaults[modelKey] = ClaudeCodeRunner.defaultModel
        }
    }
}
