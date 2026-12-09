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

    @Test("buildArguments enforces isolation flags and handles model and effort overrides")
    func buildArgumentsCases() {
        let defaults = ClaudeCodeRunner.buildArguments(prompt: "Translate", systemPrompt: nil)
        let required = [
            "-p", "--print", "--verbose", "--output-format", "stream-json",
            "--include-partial-messages", "--no-session-persistence", "--tools",
            "--strict-mcp-config", "--setting-sources",
        ]
        #expect(required.allSatisfy(defaults.contains))
        #expect(flagValue("--model", in: defaults) == "sonnet" && !defaults.contains("--effort"))
        for empty in ["", "  \n"] {
            #expect(!ClaudeCodeRunner.buildArguments(prompt: "Translate", systemPrompt: nil, model: empty)
                .contains("--model"))
        }
        let custom = ClaudeCodeRunner.buildArguments(
            prompt: "Translate",
            systemPrompt: nil,
            model: "opus",
            effort: "low"
        )
        #expect(flagValue("--model", in: custom) == "opus" && flagValue("--effort", in: custom) == "low")
    }

    @Test("parseError classifies stderr and stdout events")
    func parseErrorClassification() {
        let rateLimit = #"{"type":"result","subtype":"success","is_error":true,"#
            + #""result":"You've hit your limit \u00b7 resets 3am"}"#
        let notLoggedIn = #"{"type":"result","subtype":"success","is_error":true,"#
            + #""result":"Not logged in · Please run /login"}"#
        let authAssistant = #"{"type":"assistant","message":{"content":[{"type":"text","#
            + #""text":"Not logged in · Please run /login"}]},"error":"authentication_failed"}"#
        let generic = #"{"type":"result","subtype":"success","is_error":true,"result":"Something failed"}"#

        let cases: [(String, String, ClaudeCodeError)] = [
            ("", "Error: not logged in", .notLoggedIn),
            ("", "rate limit exceeded", .quotaExceeded(message: nil)),
            ("", "something went wrong", .cliError(message: "something went wrong")),
            (
                #"{"type":"rate_limit_event"}"# + "\n" + rateLimit,
                "",
                .quotaExceeded(message: "You've hit your limit · resets 3am")
            ),
            (#"{"type":"rate_limit_event"}"#, "", .quotaExceeded(message: nil)),
            (notLoggedIn, "", .notLoggedIn),
            (authAssistant, "", .notLoggedIn),
            (generic, "", .cliError(message: "Something failed")),
        ]
        for (stdout, stderr, expected) in cases {
            #expect(parseError(fromStdout: stdout, stderr: stderr) == expected)
        }
    }

    @Test("extractTextDelta and parseTokenUsage")
    func parsingHelpers() {
        let delta = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"#
            + #""delta":{"type":"text_delta","text":"Hello"}}}"#
        let result = #"{"type":"result","subtype":"success","is_error":false,"duration_ms":1200,"#
            + #""total_cost_usd":0.005,"usage":{"input_tokens":100,"cache_creation_input_tokens":20,"#
            + #""cache_read_input_tokens":5,"output_tokens":50}}"#
        #expect(extractTextDelta(from: delta) == "Hello")
        #expect(extractTextDelta(from: result) == nil && extractTextDelta(from: "not-json") == nil)

        let usage = parseTokenUsage(from: result)
        #expect(usage?.totalInputTokens == 125 && usage?.outputTokens == 50 && usage?.durationMs == 1200)
        #expect(usage?.totalCostUSD == 0.005)
        #expect(parseTokenUsage(from: #"{"type":"result","subtype":"success","is_error":true,"usage":{}}"#) == nil)

        var stream = ClaudeCodeStreamState()
        let decoder = JSONDecoder()
        #expect(stream.consume(line: delta, decoder: decoder) == "Hello")
        #expect(stream.consume(line: #"{"type":"rate_limit_event"}"#, decoder: decoder) == nil)
        #expect(stream.consume(line: result, decoder: decoder) == nil)
        #expect(stream.usage?.totalInputTokens == 125)
        #expect(stream.resolveError(stderr: "") == .quotaExceeded(message: nil))
    }

    @Test("settings environment loading and explicit > settings > inherited precedence")
    func settingsEnvironmentAndPrecedence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let write: (String, String) throws -> URL = { name, body in
            let url = dir.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let missing = dir.appendingPathComponent("missing.json")
        #expect(ClaudeCodeRunner.loadClaudeSettingsEnvironment(settingsURL: missing).isEmpty)
        #expect(ClaudeCodeRunner.loadClaudeSettingsEnvironment(settingsURL: try write("bad.json", "{ bad")).isEmpty)
        #expect(ClaudeCodeRunner.loadClaudeSettingsEnvironment(
            settingsURL: try write("num.json", #"{"env":{"CLAUDE_PORT":8317}}"#)
        ).isEmpty)

        let valid = try write(
            "settings.json",
            #"{"env":{"CLAUDE_CODE_EFFORT_LEVEL":"max","ANTHROPIC_AUTH_TOKEN":"tok"}}"#
        )
        let explicit = ClaudeCodeRunner.buildProcessEnvironment(
            settingsURL: valid,
            inheritedEnvironment: ["PATH": "/usr/local/bin", "CLAUDE_CODE_EFFORT_LEVEL": "high"],
            effort: "low"
        )
        #expect(explicit["CLAUDE_CODE_EFFORT_LEVEL"] == "low" && explicit["ANTHROPIC_AUTH_TOKEN"] == "tok")
        #expect(explicit["PATH"] == "/usr/local/bin")
        let stripped = ClaudeCodeRunner.buildProcessEnvironment(
            settingsURL: valid,
            inheritedEnvironment: ["CLAUDE_CODE_EFFORT_LEVEL": "high"]
        )
        #expect(stripped["CLAUDE_CODE_EFFORT_LEVEL"] == nil)
        #expect(stripped["ANTHROPIC_AUTH_TOKEN"] == "tok")
    }

    @Test("parseInitializeModels parses nested control_response models and omits efforts when unsupported")
    func parseInitializeModelsContracts() {
        let payload: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": "init-1",
                "response": [
                    "models": [
                        [
                            "value": "sonnet",
                            "displayName": "Sonnet 4.6",
                            "supportsEffort": true,
                            "supportedEffortLevels": ["low", "medium", "high"],
                        ],
                        [
                            "value": "claude-haiku-3",
                            "displayName": "Haiku 3",
                            "supportsEffort": false,
                        ],
                    ],
                ],
            ],
        ]
        let parsed = ClaudeCodeRunner.parseInitializeModels(from: payload)
        #expect(parsed.count == 2)
        #expect(parsed[0].id == "sonnet" && parsed[0].isDefault)
        #expect(parsed[0].supportedReasoningEfforts == ["low", "medium", "high"])
        #expect(parsed[1].id == "claude-haiku-3" && !parsed[1].supportsReasoning)
    }

    // MARK: Private

    private func flagValue(_ flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
