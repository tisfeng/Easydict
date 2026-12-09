//
//  GitHubCopilotEventParser.swift
//  Easydict
//
//  Created by tisfeng on 2026/09/24.
//

import Foundation

// MARK: - GitHubCopilotUsage

/// Usage reported by the Copilot CLI across both one-shot (`-p`) and ACP runs.
struct GitHubCopilotUsage {
    // MARK: Lifecycle

    init(
        premiumRequests: Double? = nil,
        sessionDurationMs: Int,
        apiDurationMs: Int? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil
    ) {
        self.premiumRequests = premiumRequests
        self.sessionDurationMs = sessionDurationMs
        self.apiDurationMs = apiDurationMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    // MARK: Internal

    /// Premium requests consumed (reported by one-shot `result`; `nil` for ACP).
    let premiumRequests: Double?
    /// Wall-clock duration of the session or request in milliseconds.
    let sessionDurationMs: Int
    /// Time spent in model API calls in milliseconds (reported by one-shot `result`).
    let apiDurationMs: Int?
    /// Input tokens reported by ACP `session/prompt` result, when available.
    let inputTokens: Int?
    /// Output tokens reported by ACP `session/prompt` result, when available.
    let outputTokens: Int?
}

// MARK: - Parse helpers

/// Returns `true` when a message indicates missing or rejected GitHub authentication.
private func isCopilotAuthenticationMessage(_ message: String) -> Bool {
    let lowercased = message.lowercased()
    return lowercased.contains("not logged in")
        || lowercased.contains("not authenticated")
        || lowercased.contains("no authentication")
        || lowercased.contains("please login")
        || lowercased.contains("please log in")
        || lowercased.contains("please sign-in")
        || lowercased.contains("please sign in")
        || lowercased.contains("please run /login")
        || lowercased.contains("unauthorized")
        || lowercased.contains("not licensed")
}

/// Returns `true` when a message indicates quota, rate-limit, or entitlement exhaustion.
private func isCopilotQuotaMessage(_ message: String) -> Bool {
    let lowercased = message.lowercased()
    return lowercased.contains("rate limit")
        || lowercased.contains("quota")
        || lowercased.contains("usage limit")
        || lowercased.contains("out of requests")
}

/// Removes the noisy macOS crash-reporting line the CLI can emit on stderr.
private func cleanedStderr(_ stderr: String) -> String {
    CLIErrorMatching.cleanedStderr(stderr)
}

/// Classifies one raw message into a `GitHubCopilotError`.
func classifyGitHubCopilotError(message: String) -> GitHubCopilotError {
    if isCopilotAuthenticationMessage(message) {
        return .notLoggedIn
    }
    if isCopilotQuotaMessage(message) {
        return .quotaExceeded(message: message)
    }
    let reason = message.lowercased()
    let invalidOption = reason.contains("invalid value") &&
        (reason.contains("for '--model ") || reason.contains("for '--reasoning-effort "))
    let invalidACPSelection = reason.contains("invalid modelid")
        || reason.contains("does not support reasoning_effort")
    if invalidOption || invalidACPSelection || reason.contains("unknown model:")
        || reason.contains("unsupported reasoning effort")
        || reason
        .range(of: #"model "[^"]+" (?:from --model flag )?is not available"#, options: .regularExpression) != nil {
        return .modelUnavailable(message: message)
    }
    return .cliError(message: message)
}

// MARK: - GitHubCopilotStreamState

/// Single-pass accumulator for newline-delimited JSON events from `copilot -p --output-format json`.
struct GitHubCopilotStreamState {
    enum EventAction: Equatable {
        case none
        case delta(String)
        case unexpectedToolUse
    }

    private(set) var didYieldText = false
    private(set) var fallbackMessage: String?
    private(set) var stdoutErrorMessage: String?
    private(set) var usage: GitHubCopilotUsage?

    /// Decodes one stdout JSON line once and returns whether to yield text or abort.
    mutating func consume(line: String, decoder: JSONDecoder = JSONDecoder()) -> EventAction {
        // Check `toolRequests` fail-closed via JSONSerialization before typed decoding so
        // schema changes on an `assistant.message` event cannot mask unexpected tool calls.
        if line.contains("assistant.message"), toolRequestCount(from: line) > 0 {
            return .unexpectedToolUse
        }

        guard let data = line.data(using: .utf8),
              let event = try? decoder.decode(GitHubCopilotJSONLine.self, from: data)
        else {
            return .none
        }

        switch event.type {
        case "assistant.message_delta":
            if let delta = event.data?.deltaContent {
                didYieldText = true
                return .delta(delta)
            }
        case "assistant.message":
            if fallbackMessage == nil,
               let content = event.data?.content,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fallbackMessage = content
            }
        case "session.error":
            if stdoutErrorMessage == nil {
                for candidate in [event.data?.error, event.data?.message] {
                    guard let candidate else { continue }
                    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    stdoutErrorMessage = trimmed
                    break
                }
            }
        case "result":
            if usage == nil,
               let rawUsage = event.usage,
               let premiumRequests = rawUsage.premiumRequests {
                usage = GitHubCopilotUsage(
                    premiumRequests: premiumRequests,
                    sessionDurationMs: rawUsage.sessionDurationMs ?? 0,
                    apiDurationMs: rawUsage.totalApiDurationMs ?? 0
                )
            }
        default:
            break
        }

        return .none
    }

    /// Resolves the final failure, preferring structured stdout reasons over stderr.
    func resolveError(stderr: String) -> GitHubCopilotError {
        if let stdoutErrorMessage {
            return classifyGitHubCopilotError(message: stdoutErrorMessage)
        }
        let stderrText = cleanedStderr(stderr)
        if !stderrText.isEmpty {
            return classifyGitHubCopilotError(message: stderrText)
        }
        return .cliError(message: String(localized: "service.github_copilot.cli_error.unknown"))
    }
}

/// Parses the CLI failure reason, preferring stdout event messages over stderr text.
func parseGitHubCopilotError(fromStdout stdout: String, stderr: String) -> GitHubCopilotError {
    var state = GitHubCopilotStreamState()
    let decoder = JSONDecoder()
    for line in stdout.components(separatedBy: "\n") where !line.isEmpty {
        _ = state.consume(line: line, decoder: decoder)
    }
    return state.resolveError(stderr: stderr)
}

/// Scans stdout for the `result` event and extracts usage.
func parseGitHubCopilotUsage(from stdout: String) -> GitHubCopilotUsage? {
    var state = GitHubCopilotStreamState()
    let decoder = JSONDecoder()
    for line in stdout.components(separatedBy: "\n") where !line.isEmpty {
        _ = state.consume(line: line, decoder: decoder)
        if let usage = state.usage {
            return usage
        }
    }
    return nil
}

/// Extracts the streamed assistant text from one CLI output line.
func extractMessageDelta(from line: String, decoder: JSONDecoder = JSONDecoder()) -> String? {
    guard let data = line.data(using: .utf8),
          let event = try? decoder.decode(GitHubCopilotJSONLine.self, from: data),
          event.type == "assistant.message_delta"
    else { return nil }
    return event.data?.deltaContent
}

/// Returns the number of tool requests the CLI reported for one output line.
///
/// Uses `JSONSerialization` rather than `JSONDecoder` on purpose: a strict decode of the
/// whole event fails when the CLI changes the shape of a tool request, which would report
/// zero tool activity exactly when the guard matters most.
func toolRequestCount(from line: String) -> Int {
    guard let data = line.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["type"] as? String == "assistant.message",
          let payload = root["data"] as? [String: Any],
          let requests = payload["toolRequests"]
    else { return 0 }

    // An explicit `null` reads as "no requests", the same as an absent field.
    if requests is NSNull { return 0 }
    // Present with an unexpected shape: fail closed rather than assume no activity.
    guard let list = requests as? [Any] else { return 1 }
    return list.count
}

/// Extracts the complete assistant text from one `assistant.message` line.
func extractMessageContent(from line: String, decoder: JSONDecoder = JSONDecoder()) -> String? {
    guard let data = line.data(using: .utf8),
          let event = try? decoder.decode(GitHubCopilotJSONLine.self, from: data),
          event.type == "assistant.message"
    else { return nil }
    return event.data?.content
}

// MARK: - GitHubCopilotJSONLine

/// One newline-delimited JSON event from the Copilot CLI's `--output-format json` output.
///
/// The `result` event carries `exitCode` and `usage` at the top level, while every other
/// event nests its payload under `data`.
struct GitHubCopilotJSONLine: Decodable {
    let type: String
    let data: GitHubCopilotEventData?
    let exitCode: Int?
    let usage: GitHubCopilotRawUsage?
}

// MARK: - GitHubCopilotEventData

/// The `data` payload shared by the CLI's event types.
struct GitHubCopilotEventData: Decodable {
    /// Incremental assistant text for `assistant.message_delta`.
    let deltaContent: String?
    /// Complete assistant text for `assistant.message`.
    let content: String?
    /// Message text for events that report one.
    let message: String?
    /// Machine-readable failure text for events that report one.
    let error: String?
}

// MARK: - GitHubCopilotRawUsage

/// Raw usage fields decoded from the `result` event.
///
/// Fields are optional because a failed run may omit them entirely; a decode failure
/// would otherwise hide the failure behind a missing-usage result.
struct GitHubCopilotRawUsage: Decodable {
    let premiumRequests: Double?
    let totalApiDurationMs: Int?
    let sessionDurationMs: Int?
}
