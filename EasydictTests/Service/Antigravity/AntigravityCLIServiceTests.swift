//
//  AntigravityCLIServiceTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("AntigravityCLIService", .serialized)
struct AntigravityCLIServiceTests {
    @Test("ACP support detection and environment allowlist filter unexpected keys")
    func acpSupportAndEnvironmentMerge() {
        #expect(AntigravityCLI
            .supportsACP(help: "Usage: antigravity acp [flags]\n  --stdio  Use stdio JSON-RPC transport\n"))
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

    @Test("ACP notification parser accepts text chunks without messageId and catches tool calls")
    func acpNotificationParser() {
        let textDelta = AntigravityACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "content": ["type": "text", "text": "你好，世界"],
                ],
            ]
        )
        #expect(textDelta == .textDelta(sessionID: "session-1", delta: "你好，世界"))

        let thoughtChunk = AntigravityACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": [
                    "sessionUpdate": "agent_thought_chunk",
                    "content": ["type": "text", "text": "thinking..."],
                ],
            ]
        )
        #expect(thoughtChunk == .ignored)

        let toolCall = AntigravityACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": ["sessionUpdate": "tool_call"],
            ]
        )
        #expect(toolCall == .unexpectedToolUse(sessionID: "session-1"))

        let toolUpdate = AntigravityACPParser.parseNotification(
            method: "session/update",
            params: [
                "sessionId": "session-1",
                "update": ["sessionUpdate": "tool_call_update"],
            ]
        )
        #expect(toolUpdate == .unexpectedToolUse(sessionID: "session-1"))

        #expect(AntigravityACPParser.validatePromptCompletion(stopReason: "end_turn", didYieldText: true) == nil)
        #expect(AntigravityACPParser.validatePromptCompletion(stopReason: "end_turn", didYieldText: false) != nil)
        #expect(AntigravityACPParser.validatePromptCompletion(
            stopReason: "cancelled",
            didYieldText: false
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

        let noThoughtState = AntigravityACPParser.parseConfigOptions([
            [
                "id": "model",
                "currentValue": "gemini-pro-orchestrator-neon",
                "options": [["value": "gemini-pro-orchestrator-neon"]],
            ],
        ])
        #expect(noThoughtState.currentModelID == "gemini-pro-orchestrator-neon")
        #expect(noThoughtState.supportedThoughtLevels.isEmpty)
        #expect(noThoughtState.currentThoughtLevel == nil)
    }

    @Test("permission denial response prefers reject_once, ignores reject_always, and validates protocol version")
    func permissionDenialAndProtocolVersion() {
        let withRejectOption = AntigravityACPParser.permissionDenialResult(params: [
            "options": [
                ["optionId": "allow-1", "kind": "allow_once"],
                ["optionId": "reject-1", "kind": "reject_once"],
            ],
        ])
        let selectedOutcome = withRejectOption["outcome"] as? [String: String]
        #expect(selectedOutcome == ["outcome": "selected", "optionId": "reject-1"])

        let rejectAlwaysOnly = AntigravityACPParser.permissionDenialResult(params: [
            "options": [
                ["optionId": "reject-always", "kind": "reject_always"],
            ],
        ])
        let cancelledFromRejectAlways = rejectAlwaysOnly["outcome"] as? [String: String]
        #expect(cancelledFromRejectAlways == ["outcome": "cancelled"])

        let fallback = AntigravityACPParser.permissionDenialResult(params: [:])
        let cancelledOutcome = fallback["outcome"] as? [String: String]
        #expect(cancelledOutcome == ["outcome": "cancelled"])

        #expect(AntigravityACPParser.isSupportedProtocolVersion(1))
        #expect(!AntigravityACPParser.isSupportedProtocolVersion(2))
        #expect(!AntigravityACPParser.isSupportedProtocolVersion(true))
        #expect(!AntigravityACPParser.isSupportedProtocolVersion(nil))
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

    @Test("local agy CLI returns available models through the ACP catalog", .tags(.requiresLocalEnvironment))
    func localCatalog() async throws {
        let snapshot = try await AntigravityACPClient.shared.fetchModelCatalog()
        #expect(!snapshot.models.isEmpty)
        await AntigravityACPClient.shared.shutdown()
    }

    @Test("local agy CLI translates through the real service path", .tags(.requiresLocalEnvironment))
    func localTranslation() async {
        let service = AntigravityCLIService()
        let result = await service.validate()
        #expect(result.error == nil)
        #expect(!(result.translatedText ?? "").isEmpty)
        await AntigravityACPClient.shared.shutdown()
    }
}
