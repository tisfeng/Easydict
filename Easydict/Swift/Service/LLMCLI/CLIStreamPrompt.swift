//
//  CLIStreamPrompt.swift
//  Easydict
//

import Foundation

// MARK: - CLIStreamPrompt

/// Formats `ChatMessage` arrays into prompt strings expected by local LLM CLIs.
enum CLIStreamPrompt {
    /// Splits system instructions from user/assistant messages for CLIs with a dedicated system flag.
    static func splitSystemAndConversation(
        from messages: [ChatMessage]
    )
        -> (systemPrompt: String?, conversationPrompt: String) {
        let systemPrompt = messages
            .filter { $0.role == .system }
            .map(\.content)
            .joined(separator: "\n\n")
        let conversationPrompt = messages
            .filter { $0.role != .system }
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
        return (systemPrompt.isEmpty ? nil : systemPrompt, conversationPrompt)
    }

    /// Concatenates all messages with role prefixes for CLIs without a separate system-prompt flag.
    static func combinedRolePrefixed(from messages: [ChatMessage]) -> String {
        messages
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
    }
}
