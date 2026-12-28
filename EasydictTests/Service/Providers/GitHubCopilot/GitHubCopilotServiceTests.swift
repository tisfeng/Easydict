//
//  GitHubCopilotServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/09/27.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("GitHubCopilotService", .serialized)
struct GitHubCopilotServiceTests {
    @Test("isolation flags and COPILOT_MODEL default follow environment and CLI options")
    func isolationAndConfiguredDefaultModel() {
        let capabilities = GitHubCopilotACPClient.capabilities(help: "--acp\n--no-remote\n--sync-session\n")
        #expect(capabilities.supportsACP)
        #expect(capabilities.isolationArguments.contains("--no-remote"))
        #expect(capabilities.isolationArguments.contains("--sync-session=off"))

        let legacy = GitHubCopilotACPClient.capabilities(help: "")
        #expect(!legacy.supportsACP)
        #expect(legacy.isolationArguments.contains("--no-remote-export"))

        #expect(GitHubCopilotACPClient
            .configuredDefaultModel(environment: ["COPILOT_MODEL": "claude-opus-4.6"]) == "claude-opus-4.6")
    }

    @Test("only model and reasoning selection errors suggest refreshing models")
    func errorClassification() {
        #expect(
            GitHubCopilotACPClient.classifyError(message: "Invalid modelId: gpt-unknown")
                == .modelUnavailable(message: "Invalid modelId: gpt-unknown")
        )
        #expect(
            GitHubCopilotACPClient.classifyError(message: "Invalid value for '--reasoning-effort': invalid")
                == .modelUnavailable(message: "Invalid value for '--reasoning-effort': invalid")
        )
        #expect(
            GitHubCopilotACPClient.classifyError(message: "No authentication information found. Please run /login")
                == .notLoggedIn
        )
        #expect(
            GitHubCopilotACPClient.classifyError(message: "Rate limit exceeded")
                == .quotaExceeded(message: "Rate limit exceeded")
        )
    }

    @Test("ACP notification parser filters non-message chunks, tool calls, and empty completions")
    func acpNotificationParser() {
        let textDelta = CLIACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "msg-1",
                    "content": ["type": "text", "text": "你好"],
                ],
            ],
            requireMessageID: true
        )
        #expect(textDelta == .textDelta(sessionID: "session-1", delta: "你好"))

        let missingMessageID = CLIACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "content": ["type": "text", "text": "diagnostic warning"],
                ],
            ],
            requireMessageID: true
        )
        #expect(missingMessageID == .ignored)

        let toolCall = CLIACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": ["sessionUpdate": "tool_call"],
            ],
            requireMessageID: true
        )
        #expect(toolCall == .unexpectedToolUse(sessionID: "session-1"))
        for didYieldText in [true, false] {
            let error = CLIACPParser.validatePromptCompletion(
                stopReason: "end_turn",
                didYieldText: didYieldText,
                serviceName: "GitHub Copilot",
                makeError: { GitHubCopilotError.cliError(message: $0) }
            )
            #expect((error == nil) == didYieldText)
        }
    }

    @Test("local Copilot CLI returns available models through the catalog", .tags(.requiresLocalEnvironment))
    func localCatalog() async throws {
        let snapshot = try await GitHubCopilotCatalogClient.fetchModelCatalog()
        #expect(!snapshot.models.isEmpty)
    }

    @Test("local Copilot CLI translates through the real service path", .tags(.requiresLocalEnvironment))
    func localTranslation() async {
        let service = GitHubCopilotService()
        let result = await service.validate()
        #expect(result.error == nil)
        #expect(!(result.translatedText ?? "").isEmpty)
    }
}
