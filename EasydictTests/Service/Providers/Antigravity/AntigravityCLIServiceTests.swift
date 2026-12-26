//
//  AntigravityCLIServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/11.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("AntigravityCLIService", .serialized)
struct AntigravityCLIServiceTests {
    @Test("ACP support detection requires all isolation flags and environment merge filters keys")
    func acpSupportAndEnvironmentMerge() {
        let fullHelp = """
        Usage: antigravity acp [flags]
          --stdio
          --include-default-customizations
          --sandbox
          --disable-telemetry
          --gemini-dir
        """
        #expect(AntigravityCLI.supportsACP(help: fullHelp))
        #expect(!AntigravityCLI.supportsACP(help: fullHelp.replacingOccurrences(
            of: "--gemini-dir",
            with: "--gemini-dir-cache"
        )))
        #expect(!AntigravityCLI.supportsACP(help: "Usage: antigravity acp [flags]\n  --stdio\n"))
        #expect(!AntigravityCLI.supportsACP(help: "Usage: antigravity [flags]\n"))

        let merged = CLIEnvironment.merge(
            inherited: ["PATH": "/custom/bin:/usr/bin"],
            loginShell: [
                "PATH": "/opt/homebrew/bin:/usr/bin",
                "GEMINI_API_KEY": "gemini-key",
                "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/adc.json",
                "GOOGLE_CLOUD_QUOTA_PROJECT": "quota-project",
                "UNRELATED_SECRET": "ignored",
            ],
            allowedKeys: AntigravityCLI.shellKeys
        )
        #expect(merged["PATH"] == "/custom/bin:/usr/bin:/opt/homebrew/bin")
        #expect(merged["GEMINI_API_KEY"] == "gemini-key")
        #expect(merged["GOOGLE_APPLICATION_CREDENTIALS"] == "/tmp/adc.json")
        #expect(merged["GOOGLE_CLOUD_QUOTA_PROJECT"] == "quota-project")
        #expect(merged["UNRELATED_SECRET"] == nil)
    }

    @Test("shared ACP parser accepts text chunks without messageId and catches tool calls")
    func acpNotificationParser() {
        let textDelta = CLIACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "content": ["type": "text", "text": "你好，世界"],
                ],
            ],
            requireMessageID: false
        )
        #expect(textDelta == .textDelta(sessionID: "session-1", delta: "你好，世界"))

        let thoughtChunk = CLIACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": [
                    "sessionUpdate": "agent_thought_chunk",
                    "content": ["type": "text", "text": "thinking..."],
                ],
            ],
            requireMessageID: false
        )
        #expect(thoughtChunk == .ignored)

        let toolCall = CLIACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": ["sessionUpdate": "tool_call"],
            ],
            requireMessageID: false
        )
        #expect(toolCall == .unexpectedToolUse(sessionID: "session-1"))

        let makeErr: (String) -> Error = { AntigravityCLIError.cliError(message: $0) }
        #expect(CLIACPParser.validatePromptCompletion(
            stopReason: "end_turn", didYieldText: true, serviceName: "Antigravity", makeError: makeErr
        ) == nil)
        #expect(CLIACPParser.validatePromptCompletion(
            stopReason: "end_turn", didYieldText: false, serviceName: "Antigravity", makeError: makeErr
        ) != nil)
        #expect(CLIACPParser.validatePromptCompletion(
            stopReason: "cancelled", didYieldText: false, serviceName: "Antigravity", makeError: makeErr
        ) is CancellationError)
    }

    @Test("configOptions parser extracts models, current values, and thought levels")
    func configOptionsParsing() {
        let state = AntigravityACPParser.parseConfigOptions([
            [
                "id": "model",
                "category": "model",
                "currentValue": "gemini-4-neon",
                "options": [
                    ["value": "gemini-4-neon", "name": "Gemini 4 Neon"],
                    ["value": "gemini-pro-orchestrator-neon", "name": "Orchestrator (Neon)"],
                ],
            ],
            [
                "id": "thought_level",
                "category": "thought_level",
                "currentValue": "high",
                "options": [
                    ["value": "xhigh", "name": "Extra"],
                    ["value": "low", "name": "Low"],
                    ["value": "medium", "name": "Medium"],
                    ["value": "high", "name": "High"],
                ],
            ],
        ])
        #expect(state.currentModelID == "gemini-4-neon")
        #expect(state.availableModelIDs == ["gemini-4-neon", "gemini-pro-orchestrator-neon"])
        #expect(state.currentThoughtLevel == "high")
        #expect(state.supportedThoughtLevels == ["low", "medium", "high", "xhigh"])
    }

    @Test("permission denial prefers reject_once and protocol version requires exact integer 1")
    func permissionDenialAndProtocolVersion() {
        let withReject = AntigravityACPParser.permissionDenialResult(params: [
            "options": [
                ["optionId": "allow-1", "kind": "allow_once"],
                ["optionId": "reject-1", "kind": "reject_once"],
            ],
        ])
        #expect((withReject["outcome"] as? [String: String]) == ["outcome": "selected", "optionId": "reject-1"])

        let rejectAlwaysOnly = AntigravityACPParser.permissionDenialResult(params: [
            "options": [["optionId": "reject-always", "kind": "reject_always"]],
        ])
        #expect((rejectAlwaysOnly["outcome"] as? [String: String]) == ["outcome": "cancelled"])

        #expect(CLIACPParser.isSupportedProtocolVersion(1))
        #expect(!CLIACPParser.isSupportedProtocolVersion(1.5))
        #expect(!CLIACPParser.isSupportedProtocolVersion(2))
        #expect(!CLIACPParser.isSupportedProtocolVersion(true))
        #expect(!CLIACPParser.isSupportedProtocolVersion(nil))
    }

    @Test("error classification distinguishes auth, quota, model unavailable, and generic errors")
    func errorClassification() {
        #expect(AntigravityCLI.classifyError(code: -32000, message: "Authentication required") == .notLoggedIn)
        #expect(
            AntigravityCLI.classifyError(code: -32602, message: "Unknown model ID: bad-model")
                == .modelUnavailable(message: "Unknown model ID: bad-model")
        )
        #expect(
            AntigravityCLI.classifyError(message: "Rate limit exceeded")
                == .quotaExceeded(message: "Rate limit exceeded")
        )
        #expect(
            AntigravityCLI.classifyError(message: "Unexpected transport failure")
                == .cliError(message: "Unexpected transport failure")
        )
    }

    @Test("local agy CLI returns available models through the isolated ACP catalog", .tags(.requiresLocalEnvironment))
    func localCatalog() async throws {
        let snapshot = try await AntigravityCLI.fetchModelCatalog()
        #expect(!snapshot.models.isEmpty)
        await AntigravityCLI.shutdown()
    }

    @Test("local agy CLI translates through the real service path", .tags(.requiresLocalEnvironment))
    func localTranslation() async {
        let service = AntigravityCLIService()
        let result = await service.validate()
        #expect(result.error == nil)
        #expect(!(result.translatedText ?? "").isEmpty)
        await AntigravityCLI.shutdown()
    }
}
