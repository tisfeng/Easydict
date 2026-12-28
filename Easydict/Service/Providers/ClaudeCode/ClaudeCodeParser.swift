//
//  ClaudeCodeParser.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/11.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLITokenUsage

/// Token usage and cost reported in the `result` event of `--output-format stream-json`.
struct CLITokenUsage {
    let inputTokens: Int
    let cacheCreationInputTokens: Int
    let cacheReadInputTokens: Int
    let outputTokens: Int
    let totalCostUSD: Double
    let durationMs: Int

    var totalInputTokens: Int {
        inputTokens + cacheCreationInputTokens + cacheReadInputTokens
    }
}

// MARK: - ClaudeCodeStreamState

/// Single-pass accumulator for newline-delimited JSON events from `claude --output-format stream-json`.
struct ClaudeCodeStreamState {
    private(set) var hasRateLimitEvent = false
    private(set) var stdoutAuthMessage: String?
    private(set) var stdoutQuotaMessage: String?
    private(set) var stdoutGenericMessage: String?
    private(set) var usage: CLITokenUsage?

    /// Decodes one stdout JSON line once, returning an incremental text delta if present.
    mutating func consume(line: String, decoder: JSONDecoder = JSONDecoder()) -> String? {
        guard let data = line.data(using: .utf8),
              let event = try? decoder.decode(CLIStreamJSONLine.self, from: data)
        else { return nil }

        if event.type == "stream_event",
           let inner = event.event,
           inner.type == "content_block_delta",
           let delta = inner.delta,
           delta.type == "text_delta" {
            return delta.text
        }

        if event.type == "rate_limit_event" { hasRateLimitEvent = true }

        if let message = stdoutErrorMessage(from: event) {
            if stdoutGenericMessage == nil { stdoutGenericMessage = message }
            if stdoutAuthMessage == nil, isClaudeAuthenticationMessage(message) { stdoutAuthMessage = message }
            if stdoutQuotaMessage == nil, isClaudeQuotaMessage(message) { stdoutQuotaMessage = message }
        }

        if let errorValue = event.error {
            if stdoutAuthMessage == nil, isClaudeAuthenticationMessage(errorValue) {
                stdoutAuthMessage = stdoutErrorMessage(from: event) ?? errorValue
            }
            if stdoutQuotaMessage == nil, isClaudeQuotaMessage(errorValue) {
                stdoutQuotaMessage = stdoutErrorMessage(from: event) ?? errorValue
            }
        }

        if usage == nil,
           event.type == "result",
           let rawUsage = event.usage,
           rawUsage.inputTokens != nil || rawUsage.cacheCreationInputTokens != nil
           || rawUsage.cacheReadInputTokens != nil || rawUsage.outputTokens != nil {
            usage = CLITokenUsage(
                inputTokens: rawUsage.inputTokens ?? 0,
                cacheCreationInputTokens: rawUsage.cacheCreationInputTokens ?? 0,
                cacheReadInputTokens: rawUsage.cacheReadInputTokens ?? 0,
                outputTokens: rawUsage.outputTokens ?? 0,
                totalCostUSD: event.totalCostUSD ?? 0,
                durationMs: event.durationMs ?? 0
            )
        }

        return nil
    }

    func resolveError(stderr: String) -> ClaudeCodeError {
        if hasRateLimitEvent {
            return .quotaExceeded(message: stdoutQuotaMessage ?? stdoutGenericMessage)
        }
        if stdoutAuthMessage != nil { return .notLoggedIn }
        if let stdoutQuotaMessage { return .quotaExceeded(message: stdoutQuotaMessage) }

        let cleaned = CLIEnvironment.cleanedStderr(stderr)
        if isClaudeAuthenticationMessage(cleaned) { return .notLoggedIn }
        if isClaudeQuotaMessage(cleaned) { return .quotaExceeded(message: nil) }
        if let stdoutGenericMessage, !stdoutGenericMessage.isEmpty {
            return .cliError(message: stdoutGenericMessage)
        }

        let message = cleaned.isEmpty ? I18nHelper.localizedString("service.claude_code.cli_error.unknown") : cleaned
        return .cliError(message: message)
    }
}

func parseClaudeCodeError(fromStdout stdout: String, stderr: String) -> ClaudeCodeError {
    var state = ClaudeCodeStreamState()
    let decoder = JSONDecoder()
    for line in stdout.components(separatedBy: "\n") where !line.isEmpty {
        _ = state.consume(line: line, decoder: decoder)
    }
    return state.resolveError(stderr: stderr)
}

// MARK: - Private helpers & models

private func isClaudeAuthenticationMessage(_ message: String) -> Bool {
    let lower = message.lowercased()
    return lower.contains("not logged in") || lower.contains("please run /login")
        || lower.contains("authentication_failed") || lower.contains("authentication failed")
        || lower.contains("unauthorized") || lower.contains("not authenticated")
        || lower.contains("invalid api key")
}

private func isClaudeQuotaMessage(_ message: String) -> Bool {
    let lower = message.lowercased()
    return lower.contains("rate limit") || lower.contains("quota") || lower.contains("usage limit")
}

private func stdoutErrorMessage(from line: CLIStreamJSONLine) -> String? {
    if line.type == "result",
       line.isError == true,
       let resultMessage = line.result?.trimmingCharacters(in: .whitespacesAndNewlines),
       !resultMessage.isEmpty {
        return resultMessage
    }
    if let errorValue = line.error?.trimmingCharacters(in: .whitespacesAndNewlines), !errorValue.isEmpty {
        let assistantMessage = line.message?.firstText?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (assistantMessage?.isEmpty == false) ? assistantMessage : errorValue
    }
    return nil
}

// MARK: - CLIStreamJSONLine

private struct CLIStreamJSONLine: Decodable {
    enum CodingKeys: String, CodingKey {
        case type, event, result, usage, message, error
        case isError = "is_error"
        case totalCostUSD = "total_cost_usd"
        case durationMs = "duration_ms"
    }

    let type: String
    let event: CLIInnerEvent?
    let result: String?
    let isError: Bool?
    let message: CLIStreamMessage?
    let error: String?
    let usage: CLIRawUsage?
    let totalCostUSD: Double?
    let durationMs: Int?
}

// MARK: - CLIRawUsage

private struct CLIRawUsage: Decodable {
    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case cacheCreationInputTokens = "cache_creation_input_tokens"
        case cacheReadInputTokens = "cache_read_input_tokens"
        case outputTokens = "output_tokens"
    }

    let inputTokens: Int?
    let cacheCreationInputTokens: Int?
    let cacheReadInputTokens: Int?
    let outputTokens: Int?
}

// MARK: - CLIStreamMessage

private struct CLIStreamMessage: Decodable {
    let content: [CLIStreamMessageContent]?

    var firstText: String? { content?.first(where: { $0.type == "text" })?.text }
}

// MARK: - CLIStreamMessageContent

private struct CLIStreamMessageContent: Decodable {
    let type: String
    let text: String?
}

// MARK: - CLIInnerEvent

private struct CLIInnerEvent: Decodable {
    let type: String
    let delta: CLITextDelta?
}

// MARK: - CLITextDelta

private struct CLITextDelta: Decodable {
    let type: String
    let text: String?
}

// MARK: - Model catalog

extension ClaudeCodeRunner {
    /// Parses models, resolved aliases, and default ID from a Claude `initialize` payload.
    static func parseInitializeCatalog(
        from root: [String: Any],
        configuredDefaultModel: String? = nil
    )
        -> (models: [CLIModel], defaultModelID: String?) {
        let outer = (root["response"] as? [String: Any]) ?? root
        if outer["subtype"] as? String == "error" { return ([], nil) }
        let inner = (outer["response"] as? [String: Any]) ?? outer
        guard let entries = inner["models"] as? [[String: Any]] else { return ([], nil) }

        var seen = Set<String>()
        var defaultResolvedModel: String?
        var parsedEntries: [(id: String, aliases: [String], efforts: [String], fast: Bool)] = []

        for entry in entries {
            let rawID = (entry["value"] as? String ?? entry["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawID.isEmpty else { continue }

            let resolvedID = (entry["resolvedModel"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rawID == "default" {
                if let resolvedID, !resolvedID.isEmpty { defaultResolvedModel = resolvedID }
                continue
            }
            guard seen.insert(rawID).inserted else { continue }

            let rawEfforts = entry["supportedEffortLevels"] as? [String] ?? []
            let supportsEffort = (entry["supportsEffort"] as? Bool == true) || !rawEfforts.isEmpty
            let efforts = supportsEffort
                ? (rawEfforts.isEmpty ? CLIReasoningEffort.fallbackEfforts : rawEfforts)
                : []
            let aliases = (resolvedID != nil && !resolvedID!.isEmpty && resolvedID != rawID) ? [resolvedID!] : []
            parsedEntries.append((rawID, aliases, efforts, entry["supportsFastMode"] as? Bool == true))
        }

        let trimmedConfigured = configuredDefaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedDefaultID: String? = if !trimmedConfigured.isEmpty, trimmedConfigured != "default" {
            parsedEntries.first { $0.id == trimmedConfigured || $0.aliases.contains(trimmedConfigured) }?.id
                ?? trimmedConfigured
        } else if let defaultResolvedModel, !defaultResolvedModel.isEmpty {
            parsedEntries.first { $0.id == defaultResolvedModel || $0.aliases.contains(defaultResolvedModel) }?.id
                ?? defaultResolvedModel
        } else {
            parsedEntries.first(where: { $0.id == defaultModel })?.id ?? parsedEntries.first?.id
        }

        let models = parsedEntries.map { entry in
            CLIModel(
                id: entry.id,
                aliases: entry.aliases,
                supportedReasoningEfforts: entry.efforts,
                isDefault: entry.id == resolvedDefaultID,
                supportsFastMode: entry.fast,
                supportsImages: true
            )
        }
        return (models, resolvedDefaultID)
    }
}
