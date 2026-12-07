//
//  ClaudeCodeCLIRunnerTests.swift
//  EasydictTests
//
//  Created by Karl on 2026/04/07.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("ClaudeCodeCLIRunner")
struct ClaudeCodeCLIRunnerTests {
    // MARK: Internal

    @Test("buildArguments includes required print flags and handles model and effort overrides")
    func buildArgumentsCases() {
        let defaults = ClaudeCodeRunner.buildArguments(prompt: "Translate this", systemPrompt: nil)
        for flag in ["-p", "--print", "--verbose", "--output-format", "stream-json", "--include-partial-messages"] {
            #expect(defaults.contains(flag))
        }
        if let idx = defaults.firstIndex(of: "--model") {
            #expect(defaults[idx + 1] == "sonnet")
        } else {
            Issue.record("Expected default --model sonnet")
        }
        #expect(!defaults.contains("--effort"))

        for emptyModel in ["", "  \n"] {
            #expect(!ClaudeCodeRunner.buildArguments(prompt: "Translate", systemPrompt: nil, model: emptyModel)
                .contains("--model"))
        }

        let withModel = ClaudeCodeRunner.buildArguments(prompt: "Translate", systemPrompt: nil, model: "opus")
        if let mIdx = withModel.firstIndex(of: "--model") {
            #expect(withModel[mIdx + 1] == "opus")
        } else {
            Issue.record("Expected custom --model opus")
        }
        #expect(!withModel.contains("--effort"))

        let withEffort = ClaudeCodeRunner.buildArguments(prompt: "Translate", systemPrompt: nil, effort: "low")
        if let mIdx = withEffort.firstIndex(of: "--model"), let eIdx = withEffort.firstIndex(of: "--effort") {
            #expect(withEffort[mIdx + 1] == "sonnet" && withEffort[eIdx + 1] == "low")
        } else {
            Issue.record("Expected default --model and custom --effort")
        }

        #expect(ClaudeCodeEffort.default.cliValue == nil)
        #expect(ClaudeCodeEffort.low.cliValue == "low" && ClaudeCodeEffort.max.cliValue == "max")
    }

    @Test("parseError classifies stderr and stdout events")
    func parseErrorClassification() {
        let rateLimitResult = #"{"type":"result","subtype":"success","is_error":true,"result":"You've hit your limit \u00b7 resets 3am","#
            + #""duration_ms":100,"num_turns":1,"total_cost_usd":0,"usage":{},"modelUsage":{}}"#
        let notLoggedInResult = #"{"type":"result","subtype":"success","is_error":true,"result":"Not logged in · Please run /login","#
            + #""duration_ms":91,"total_cost_usd":0,"usage":{},"modelUsage":{}}"#
        let authFailedAssistant = #"{"type":"assistant","message":{"content":[{"type":"text","text":"Not logged in · Please run /login"}]},"#
            + #""error":"authentication_failed"}"#
        let genericErrorResult = #"{"type":"result","subtype":"success","is_error":true,"result":"Something failed upstream","#
            + #""duration_ms":91,"total_cost_usd":0,"usage":{},"modelUsage":{}}"#

        let cases: [(stdout: String, stderr: String, expected: ClaudeCodeError)] = [
            ("", "Error: not logged in", .notLoggedIn),
            ("", "authentication failed", .notLoggedIn),
            ("", "rate limit exceeded", .quotaExceeded(message: nil)),
            ("", "usage limit reached", .quotaExceeded(message: nil)),
            ("", "something went wrong", .cliError(message: "something went wrong")),
            (
                #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}"# + "\n" + rateLimitResult,
                "",
                .quotaExceeded(message: "You've hit your limit · resets 3am")
            ),
            (#"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected"}}"#, "", .quotaExceeded(message: nil)),
            (notLoggedInResult, "", .notLoggedIn),
            (authFailedAssistant, "", .notLoggedIn),
            (genericErrorResult, "", .cliError(message: "Something failed upstream")),
        ]

        for testCase in cases {
            #expect(parseError(fromStdout: testCase.stdout, stderr: testCase.stderr) == testCase.expected)
        }
    }

    @Test("extractTextDelta, parseTokenUsage, runWhich, and login shell helpers")
    func parsingAndShellHelpers() {
        let deltaLine = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"#
            + #""delta":{"type":"text_delta","text":"Hello"}}}"#
        let nonDeltaLine = #"{"type":"result","subtype":"success","is_error":false,"result":"ok","#
            + #""duration_ms":500,"num_turns":1,"total_cost_usd":0.001,"#
            + #""usage":{"input_tokens":10,"cache_creation_input_tokens":0,"#
            + #""cache_read_input_tokens":0,"output_tokens":5},"modelUsage":{}}"#
        #expect(extractTextDelta(from: deltaLine) == "Hello")
        #expect(extractTextDelta(from: nonDeltaLine) == nil)
        #expect(extractTextDelta(from: "not-json") == nil)

        let usageLine = #"{"type":"result","subtype":"success","is_error":false,"result":"ok","#
            + #""duration_ms":1200,"num_turns":1,"total_cost_usd":0.005,"#
            + #""usage":{"input_tokens":100,"cache_creation_input_tokens":20,"#
            + #""cache_read_input_tokens":5,"output_tokens":50},"modelUsage":{}}"#
        let usage = parseTokenUsage(from: usageLine)
        #expect(usage?.inputTokens == 100 && usage?.cacheCreationInputTokens == 20 && usage?.cacheReadInputTokens == 5)
        #expect(usage?.outputTokens == 50 && usage?.totalCostUSD == 0.005 && usage?.durationMs == 1200 && usage?
            .totalInputTokens == 125)
        #expect(parseTokenUsage(from: #"{"type":"stream_event","event":{"type":"message_start"}}"#) == nil)
        let emptyUsageLine = #"{"type":"result","subtype":"success","is_error":true,"result":"rate limited","#
            + #""duration_ms":100,"num_turns":1,"total_cost_usd":0,"usage":{},"modelUsage":{}}"#
        #expect(parseTokenUsage(from: emptyUsageLine) == nil)

        #expect(ClaudeCodeRunner.runWhich("sh")?.contains("/sh") == true)
        #expect(ClaudeCodeRunner.runWhich("__nonexistent_binary_xyz__") == nil)
        #expect(ClaudeCodeRunner.resolveLoginShellPath(environmentShell: "/bin/sh") == "/bin/sh")
        #expect(ClaudeCodeRunner.resolveLoginShellPath(environmentShell: "fish") == "/bin/zsh")
        #expect(ClaudeCodeRunner.resolveLoginShellPath(environmentShell: "/tmp/not-a-shell") == "/bin/zsh")
    }

    @Test("loadClaudeSettingsEnvironment loads valid string maps and rejects missing, malformed, or non-string files")
    func loadClaudeSettingsEnvironmentCases() throws {
        let validURL =
            try makeTemporarySettingsFile(
                #"{"env":{"ANTHROPIC_AUTH_TOKEN":"token-123","ANTHROPIC_BASE_URL":"http://127.0.0.1:8317"}}"#
            )
        let validEnv = ClaudeCodeRunner.loadClaudeSettingsEnvironment(settingsURL: validURL)
        #expect(validEnv["ANTHROPIC_AUTH_TOKEN"] == "token-123" && validEnv["ANTHROPIC_BASE_URL"] ==
            "http://127.0.0.1:8317")

        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("settings.json")
        #expect(ClaudeCodeRunner.loadClaudeSettingsEnvironment(settingsURL: missingURL).isEmpty)
        #expect(ClaudeCodeRunner
            .loadClaudeSettingsEnvironment(settingsURL: try makeTemporarySettingsFile("{ invalid json")).isEmpty)
        #expect(ClaudeCodeRunner
            .loadClaudeSettingsEnvironment(
                settingsURL: try makeTemporarySettingsFile(
                    #"{"env":{"ANTHROPIC_AUTH_TOKEN":"token-123","CLAUDE_PORT":8317}}"#
                )
            )
            .isEmpty)
    }

    @Test("buildProcessEnvironment enforces explicit effort > settings > inherited precedence")
    func buildProcessEnvironmentPrecedence() throws {
        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("settings.json")
        let settingsURL = try makeTemporarySettingsFile(
            #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"max","ANTHROPIC_AUTH_TOKEN":"token-123","HTTPS_PROXY":"http://127.0.0.1:8317"}}"#
        )

        #expect(ClaudeCodeRunner.buildProcessEnvironment(
            settingsURL: missingURL,
            inheritedEnvironment: ["CLAUDE_CODE_EFFORT_LEVEL": "max"],
            effort: "low"
        )["CLAUDE_CODE_EFFORT_LEVEL"] == "low")
        #expect(ClaudeCodeRunner
            .buildProcessEnvironment(settingsURL: missingURL, inheritedEnvironment: [:])["CLAUDE_CODE_EFFORT_LEVEL"] ==
            nil)

        let explicitOverSettings = ClaudeCodeRunner.buildProcessEnvironment(
            settingsURL: settingsURL,
            inheritedEnvironment: ["PATH": "/usr/local/bin"],
            effort: "low"
        )
        #expect(explicitOverSettings["CLAUDE_CODE_EFFORT_LEVEL"] == "low")
        #expect(explicitOverSettings["ANTHROPIC_AUTH_TOKEN"] == "token-123")
        #expect(explicitOverSettings["HTTPS_PROXY"] == "http://127.0.0.1:8317")
        #expect(explicitOverSettings["PATH"] == "/usr/local/bin")

        let settingsOverInherited = ClaudeCodeRunner.buildProcessEnvironment(
            settingsURL: settingsURL,
            inheritedEnvironment: ["CLAUDE_CODE_EFFORT_LEVEL": "high"]
        )
        #expect(settingsOverInherited["CLAUDE_CODE_EFFORT_LEVEL"] == "max")
    }

    // MARK: Private

    private func makeTemporarySettingsFile(_ content: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settingsURL = dir.appendingPathComponent("settings.json")
        try content.write(to: settingsURL, atomically: true, encoding: .utf8)
        return settingsURL
    }
}
