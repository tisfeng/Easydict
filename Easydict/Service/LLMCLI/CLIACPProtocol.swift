//
//  CLIACPProtocol.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLIACPUsage

/// Usage metrics reported by an ACP prompt turn.
struct CLIACPUsage: Sendable {
    // MARK: Lifecycle

    init(result: [String: Any], durationMs: Int) {
        let usage = result["usage"] as? [String: Any]
        self.sessionDurationMs = durationMs
        self.inputTokens = (usage?["inputTokens"] as? NSNumber)?.intValue
        self.outputTokens = (usage?["outputTokens"] as? NSNumber)?.intValue
        self.thoughtTokens = (usage?["thoughtTokens"] as? NSNumber)?.intValue
        self.cachedReadTokens = (usage?["cachedReadTokens"] as? NSNumber)?.intValue
    }

    // MARK: Internal

    let sessionDurationMs: Int
    let inputTokens: Int?
    let outputTokens: Int?
    let thoughtTokens: Int?
    let cachedReadTokens: Int?
}

// MARK: - CLIACPParser

/// Shared ACP notification, protocol-version, and prompt-completion parser.
enum CLIACPParser {
    enum SessionUpdate: Equatable {
        case textDelta(sessionID: String, delta: String)
        case unexpectedToolUse(sessionID: String)
        case ignored
    }

    static func isSupportedProtocolVersion(_ rawValue: Any?) -> Bool {
        guard let number = rawValue as? NSNumber,
              CFBooleanGetTypeID() != CFGetTypeID(number)
        else { return false }
        return number.doubleValue == 1
    }

    static func parseNotification(
        method: String,
        params: [String: Any],
        requireMessageID: Bool
    )
        -> SessionUpdate {
        guard method == "session/update",
              let sessionID = params["sessionId"] as? String, !sessionID.isEmpty,
              let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String
        else { return .ignored }

        switch kind {
        case "agent_message_chunk":
            if requireMessageID {
                guard let messageID = update["messageId"] as? String, !messageID.isEmpty else {
                    return .ignored
                }
            }
            guard let content = update["content"] as? [String: Any],
                  content["type"] as? String == "text" || content["type"] == nil,
                  let text = content["text"] as? String, !text.isEmpty
            else { return .ignored }
            return .textDelta(sessionID: sessionID, delta: text)

        case "tool_call", "tool_call_update":
            return .unexpectedToolUse(sessionID: sessionID)

        default:
            return .ignored
        }
    }

    static func validatePromptCompletion(
        stopReason: String?,
        didYieldText: Bool,
        serviceName: String,
        makeError: (String) -> Error
    )
        -> Error? {
        if stopReason == "cancelled" {
            return CancellationError()
        }
        if stopReason == nil || stopReason == "end_turn" {
            return didYieldText ? nil : makeError("ACP turn produced no text")
        }
        return makeError("\(serviceName) stopped early: \(stopReason ?? "unknown")")
    }
}
