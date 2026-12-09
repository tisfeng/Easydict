//
//  ClaudeCodeParser.swift
//  Easydict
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
        else {
            return nil
        }

        if event.type == "stream_event",
           let inner = event.event,
           inner.type == "content_block_delta",
           let delta = inner.delta,
           delta.type == "text_delta" {
            return delta.text
        }

        if event.type == "rate_limit_event" {
            hasRateLimitEvent = true
        }

        if let message = stdoutErrorMessage(from: event) {
            if stdoutGenericMessage == nil {
                stdoutGenericMessage = message
            }
            if stdoutAuthMessage == nil, isClaudeAuthenticationMessage(message) {
                stdoutAuthMessage = message
            }
            if stdoutQuotaMessage == nil, isClaudeQuotaMessage(message) {
                stdoutQuotaMessage = message
            }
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
           let rawUsage = event.usage {
            let hasAnyTokenField = rawUsage.inputTokens != nil
                || rawUsage.cacheCreationInputTokens != nil
                || rawUsage.cacheReadInputTokens != nil
                || rawUsage.outputTokens != nil
            if hasAnyTokenField {
                usage = CLITokenUsage(
                    inputTokens: rawUsage.inputTokens ?? 0,
                    cacheCreationInputTokens: rawUsage.cacheCreationInputTokens ?? 0,
                    cacheReadInputTokens: rawUsage.cacheReadInputTokens ?? 0,
                    outputTokens: rawUsage.outputTokens ?? 0,
                    totalCostUSD: event.totalCostUSD ?? 0,
                    durationMs: event.durationMs ?? 0
                )
            }
        }

        return nil
    }

    /// Resolves the final failure from accumulated stdout events and trailing stderr.
    func resolveError(stderr: String) -> ClaudeCodeError {
        if hasRateLimitEvent {
            return .quotaExceeded(message: stdoutQuotaMessage ?? stdoutGenericMessage)
        }
        if stdoutAuthMessage != nil {
            return .notLoggedIn
        }
        if let stdoutQuotaMessage {
            return .quotaExceeded(message: stdoutQuotaMessage)
        }

        let cleaned = CLIErrorMatching.cleanedStderr(stderr)
        if isClaudeAuthenticationMessage(cleaned) {
            return .notLoggedIn
        }
        if isClaudeQuotaMessage(cleaned) {
            return .quotaExceeded(message: nil)
        }
        if let stdoutGenericMessage, !stdoutGenericMessage.isEmpty {
            return .cliError(message: stdoutGenericMessage)
        }

        let message = cleaned.isEmpty ? String(localized: "service.claude_code.cli_error.unknown") : cleaned
        return .cliError(message: message)
    }
}

/// Parses a `ClaudeCodeError` by inspecting stdout JSON events first, then falling back to stderr.
func parseError(fromStdout stdout: String, stderr: String) -> ClaudeCodeError {
    var state = ClaudeCodeStreamState()
    let decoder = JSONDecoder()
    for line in stdout.components(separatedBy: "\n") where !line.isEmpty {
        _ = state.consume(line: line, decoder: decoder)
    }
    return state.resolveError(stderr: stderr)
}

/// Scans stdout for the `result` event and extracts token usage.
func parseTokenUsage(from stdout: String) -> CLITokenUsage? {
    var state = ClaudeCodeStreamState()
    let decoder = JSONDecoder()
    for line in stdout.components(separatedBy: "\n") where !line.isEmpty {
        _ = state.consume(line: line, decoder: decoder)
        if let usage = state.usage {
            return usage
        }
    }
    return nil
}

/// Extracts the text delta string when `line` represents a `content_block_delta` event.
func extractTextDelta(from line: String, decoder: JSONDecoder = JSONDecoder()) -> String? {
    var state = ClaudeCodeStreamState()
    return state.consume(line: line, decoder: decoder)
}

// MARK: - Private helpers & models

private func isClaudeAuthenticationMessage(_ message: String) -> Bool {
    let lowercased = message.lowercased()
    return lowercased.contains("not logged in")
        || lowercased.contains("please run /login")
        || lowercased.contains("authentication_failed")
        || lowercased.contains("authentication failed")
        || lowercased.contains("unauthorized")
        || lowercased.contains("not authenticated")
}

private func isClaudeQuotaMessage(_ message: String) -> Bool {
    let lowercased = message.lowercased()
    return lowercased.contains("rate limit")
        || lowercased.contains("quota")
        || lowercased.contains("usage limit")
}

private func stdoutErrorMessage(from line: CLIStreamJSONLine) -> String? {
    if line.type == "result",
       line.isError == true,
       let resultMessage = line.result?.trimmingCharacters(in: .whitespacesAndNewlines),
       !resultMessage.isEmpty {
        return resultMessage
    }

    if let errorValue = line.error?.trimmingCharacters(in: .whitespacesAndNewlines),
       !errorValue.isEmpty {
        let assistantMessage = line.message?.firstText?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let assistantMessage, !assistantMessage.isEmpty {
            return assistantMessage
        }
        return errorValue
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

    var firstText: String? {
        content?.first(where: { $0.type == "text" })?.text
    }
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
