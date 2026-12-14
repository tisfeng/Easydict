//
//  ClaudeCodeCLIRunnerTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("ClaudeCodeCLIRunner")
struct ClaudeCodeCLIRunnerTests {
    @Test("buildArguments enforces isolation flags and handles model and effort overrides")
    func isolationArgumentsAndEffort() {
        let arguments = ClaudeCodeRunner.buildArguments(
            prompt: "Translate hello",
            systemPrompt: "Be concise",
            model: "haiku",
            effort: "low"
        )
        #expect(arguments.contains("--no-session-persistence"))
        #expect(arguments.contains("--tools"))
        #expect(arguments.contains("--strict-mcp-config"))
        #expect(arguments.contains("--setting-sources"))
        #expect(arguments.contains("--model"))
        #expect(arguments.contains("haiku"))
        #expect(arguments.contains("--effort"))
        #expect(arguments.contains("low"))
        #expect(arguments.contains("--system-prompt"))
        #expect(!arguments.contains("--settings"))
        let fast = ClaudeCodeRunner.buildArguments(prompt: "Hello", systemPrompt: nil, model: "opus", speed: .fast)
        #expect(fast.suffix(2) == ["--settings", #"{"fastMode":true}"#])
    }

    @Test("ClaudeCodeStreamState accumulates deltas, usage, and classifies errors")
    func streamStateAndErrorClassification() {
        var state = ClaudeCodeStreamState()
        let deltaLine = #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"你好"}}}"#
        let usageLine = #"{"type":"result","total_cost_usd":0.01,"duration_ms":250,"usage":{"input_tokens":10,"output_tokens":5}}"#

        #expect(state.consume(line: deltaLine) == "你好")
        #expect(state.consume(line: usageLine) == nil)
        #expect(state.usage?.totalInputTokens == 10)
        #expect(state.usage?.outputTokens == 5)

        let authEvent = #"{"type":"result","is_error":true,"result":"Invalid API key · Fix external API key"}"#
        #expect(parseClaudeCodeError(fromStdout: authEvent, stderr: "") == .notLoggedIn)

        let quotaEvent = #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}"#
        #expect(parseClaudeCodeError(fromStdout: quotaEvent, stderr: "") == .quotaExceeded(message: nil))
    }

    @Test("parseInitializeCatalog resolves default entry, aliases, and efforts")
    func initializeCatalog() {
        let payload: [String: Any] = [
            "response": [
                "models": [
                    [
                        "value": "default",
                        "resolvedModel": "claude-sonnet-5-5",
                        "supportsEffort": true,
                    ],
                    [
                        "value": "sonnet",
                        "supportsFastMode": true,
                        "resolvedModel": "claude-sonnet-5-5",
                        "supportsEffort": true,
                        "supportedEffortLevels": ["low", "medium", "high"],
                    ],
                    [
                        "value": "haiku",
                        "resolvedModel": "claude-haiku-5-5",
                        "supportsEffort": false,
                    ],
                ],
            ],
        ]

        let catalog = ClaudeCodeRunner.parseInitializeCatalog(
            from: payload,
            configuredDefaultModel: "claude-sonnet-5-5"
        )
        #expect(catalog.defaultModelID == "sonnet")
        #expect(catalog.models.count == 2)
        #expect(catalog.models.filter { $0.supportsFastMode == true }.map(\.id) == ["sonnet"])
        #expect(catalog.models.first(where: { $0.id == "sonnet" })?.aliases == ["claude-sonnet-5-5"])
        #expect(catalog.models.first(where: { $0.id == "sonnet" })?.supportedReasoningEfforts == [
            "low",
            "medium",
            "high",
        ])
        #expect(catalog.models.first(where: { $0.id == "haiku" })?.supportedReasoningEfforts.isEmpty == true)

        let implicitDefault = ClaudeCodeRunner.parseInitializeCatalog(
            from: payload,
            configuredDefaultModel: "default"
        )
        #expect(implicitDefault.defaultModelID == "sonnet")
    }
}
