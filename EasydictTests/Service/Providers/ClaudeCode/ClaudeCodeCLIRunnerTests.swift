//
//  ClaudeCodeCLIRunnerTests.swift
//  EasydictTests
//
//  Created by choykarl on 2026/04/08.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("ClaudeCodeCLIRunner")
struct ClaudeCodeCLIRunnerTests {
    @Test("Claude children inherit only runtime keys and one source of provider configuration")
    func childEnvironmentIsolation() {
        let key = "ANTHROPIC_API_KEY"
        let endpoint = "ANTHROPIC_BASE_URL"
        let shell = [endpoint: "https://example.invalid", "PATH": "/bin", "UNRELATED_SHELL": "shell"]
        let host = [key: key, "HOME": "/home", "PATH": "/usr/bin", "UNRELATED_HOST": "host"]
        let env = ClaudeCodeRunner.childEnvironment(inherited: host, loginShell: shell, settings: [:])
        #expect(env == [key: key, "HOME": "/home", "PATH": "/usr/bin:/bin"])

        let settings = [endpoint: "https://configured.invalid", "API_TIMEOUT_MS": "5000"]
        let configured = ClaudeCodeRunner.childEnvironment(inherited: host, loginShell: shell, settings: settings)
        #expect(configured[key] == nil)
        #expect(configured[endpoint] == settings[endpoint])
        #expect(configured["API_TIMEOUT_MS"] == "5000")

        let token = "ANTHROPIC_AUTH_TOKEN"
        let gateway = [endpoint: "https://example.invalid", token: token]
        let fallback = ClaudeCodeRunner.childEnvironment(inherited: [:], loginShell: gateway, settings: [:])
        #expect(fallback == gateway)
    }

    @Test("Cloud credentials stay with the configured provider")
    func cloudEnvironmentIsolation() {
        let token = "AWS_BEARER_TOKEN_BEDROCK"
        let vertex = "GOOGLE_APPLICATION_CREDENTIALS"
        let bedrock = ["CLAUDE_CODE_USE_BEDROCK": "1", "AWS_PROFILE": "work", token: token]
        let host = bedrock.merging([vertex: vertex]) { _, value in value }
        let cloud = ClaudeCodeRunner.childEnvironment(inherited: host, loginShell: [:], settings: [:])
        #expect(cloud == bedrock)

        let route = ["CLAUDE_CODE_USE_BEDROCK": "1", "ANTHROPIC_BEDROCK_BASE_URL": "https://example.invalid"]
        let isolated = ClaudeCodeRunner.childEnvironment(inherited: route, loginShell: [:], settings: [token: token])
        #expect(isolated == [token: token])

        let google = ["CLAUDE_CODE_USE_VERTEX": "1", vertex: vertex]
        let configured = ClaudeCodeRunner.childEnvironment(inherited: google, loginShell: bedrock, settings: [:])
        #expect(configured == google)
    }

    @Test("buildArguments enforces isolation flags and handles model and effort overrides")
    func isolationArgumentsAndEffort() {
        let arguments = ClaudeCodeRunner.buildArguments(
            systemPrompt: "Be concise",
            model: "haiku",
            effort: "low"
        )
        #expect(arguments.contains("--no-session-persistence"))
        #expect(arguments.contains("--input-format"))
        #expect(arguments.contains("--tools"))
        #expect(arguments.contains("--strict-mcp-config"))
        #expect(arguments.contains("--setting-sources"))
        #expect(arguments.contains("--model"))
        #expect(arguments.contains("haiku"))
        #expect(arguments.contains("--effort"))
        #expect(arguments.contains("low"))
        #expect(arguments.contains("--system-prompt"))
        #expect(!arguments.contains("--settings"))
        let fast = ClaudeCodeRunner.buildArguments(systemPrompt: nil, model: "opus", speed: .fast)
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
