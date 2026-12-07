//
//  CodexCLIRunnerTests.swift
//  EasydictTests
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

private let expectedDisabledCodexFeatures = [
    "shell_tool", "shell_snapshot", "browser_use", "browser_use_external", "in_app_browser",
    "computer_use", "image_generation", "apps", "plugins", "hooks", "multi_agent",
    "skill_mcp_dependency_install", "tool_call_mcp_elicitation", "tool_suggest", "workspace_dependencies",
]

// MARK: - CodexCLIRunnerTests

@Suite("CodexCLIRunner")
struct CodexCLIRunnerTests {
    // MARK: - buildArguments

    @Test("buildArguments includes required flags, disabled features before --, and stdin prompt")
    func buildArgumentsDefaultsAndIsolation() {
        let arguments = CodexCLIRunner.buildArguments(workingDirectory: "/tmp")
        for flag in ["exec", "--json", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "-C", "/tmp"] {
            #expect(arguments.contains(flag))
        }
        let disabled = arguments.indices.compactMap { index -> String? in
            arguments[index] == "--disable" && arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
        }
        #expect(disabled == expectedDisabledCodexFeatures)
        let terminatorIndex = arguments.firstIndex(of: "--")
        #expect(terminatorIndex != nil)
        if let terminatorIndex {
            for index in arguments.indices where arguments[index] == "--disable" {
                #expect(index + 1 < terminatorIndex)
            }
            #expect(arguments.indices.contains(terminatorIndex + 1))
            #expect(arguments[terminatorIndex + 1] == "-")
            #expect(terminatorIndex + 1 == arguments.index(before: arguments.endIndex))
        }
        #expect(!arguments.contains("--looks-like-a-flag"))
    }

    @Test("buildArguments handles model and reasoningEffort overrides")
    func buildArgumentsOverrides() {
        let omitted = CodexCLIRunner.buildArguments(workingDirectory: "/tmp", model: "", reasoningEffort: nil)
        #expect(!omitted.contains("-m"))
        #expect(!omitted.contains("-c"))

        let withModel = CodexCLIRunner.buildArguments(workingDirectory: "/tmp", model: "  gpt-5-mini  ")
        #expect(withModel.contains("-m") && withModel.contains("gpt-5-mini") && !withModel.contains("  gpt-5-mini  "))
        #expect(!withModel.contains("-c"))

        let withEffort = CodexCLIRunner.buildArguments(workingDirectory: "/tmp", reasoningEffort: "low")
        #expect(!withEffort.contains("-m") && withEffort.contains("-c") && withEffort
            .contains("model_reasoning_effort=low"))

        let withBoth = CodexCLIRunner.buildArguments(
            workingDirectory: "/tmp",
            model: "gpt-5-mini",
            reasoningEffort: "low"
        )
        #expect(withBoth.contains("-m") && withBoth.contains("model_reasoning_effort=low"))
        if let mIdx = withBoth.firstIndex(of: "-m"), let endIdx = withBoth.firstIndex(of: "--") {
            #expect(mIdx < endIdx)
        }
    }

    // MARK: - parseCodexError

    @Test("parseCodexError classifies stderr and stdout JSONL errors", arguments: [
        ("", "Error: not signed in", CodexCLIError.notLoggedIn),
        ("", "OPENAI_API_KEY is not set", .notLoggedIn),
        ("", "rate limit reached", .quotaExceeded(message: nil)),
        ("", "insufficient_quota: please add credits", .quotaExceeded(message: nil)),
        ("", "something went wrong", .cliError(message: "something went wrong")),
        (#"{"type":"turn.failed","error":"Not signed in. Please run codex login."}"#, "", .notLoggedIn),
        (
            #"{"type":"turn.failed","error":{"message":"Not signed in. Please run codex login.","code":"unauthorized"}}"#,
            "",
            .notLoggedIn
        ),
        (
            #"{"type":"turn.failed","error":"Rate limit exceeded for requests"}"#,
            "",
            .quotaExceeded(message: "Rate limit exceeded for requests")
        ),
        (
            #"{"type":"turn.failed","error":{"message":"Rate limit exceeded for requests","type":"rate_limit_error"}}"#,
            "",
            .quotaExceeded(message: "Rate limit exceeded for requests")
        ),
        (
            #"{"type":"turn.failed","error":"Something failed upstream"}"#,
            "",
            .cliError(message: "Something failed upstream")
        ),
        (
            #"{"type":"turn.failed","error":{"message":"Something failed upstream","code":"unknown"}}"#,
            "",
            .cliError(message: "Something failed upstream")
        ),
    ])
    func parseCodexErrorClassification(stdout: String, stderr: String, expected: CodexCLIError) {
        #expect(parseCodexError(fromStdout: stdout, stderr: stderr) == expected)
    }

    @Test("parseCodexError ignores benign stderr noise and non-failure events, preferring latest failure")
    func parseCodexErrorPrecedenceAndNoise() {
        let noisyStderr = parseCodexError(
            fromStdout: "",
            stderr: "Reading additional input from stdin...\nShell cwd was reset to /Users/foo"
        )
        if case .cliError = noisyStderr {} else {
            Issue.record("expected cliError, got \(noisyStderr)")
        }

        let agentMsg = #"{"type":"item.completed","item":{"id":"item_0","type":"agent_message","#
            + #""text":"HTTP 401 means unauthorized; rate limit is unrelated."}}"#
        let reasoning = #"{"type":"item.completed","item":{"id":"item_1","type":"reasoning","#
            + #""text":"Considering quota and 429 handling..."}}"#
        #expect(parseCodexError(fromStdout: agentMsg + "\n" + reasoning, stderr: "boom") == .cliError(message: "boom"))

        let turnFailed = #"{"type":"turn.failed","error":"Rate limit exceeded for requests"}"#
        #expect(parseCodexError(fromStdout: agentMsg + "\n" + turnFailed, stderr: "") ==
            .quotaExceeded(message: "Rate limit exceeded for requests"))

        let transient = #"{"type":"error","message":"Reconnecting to OpenAI..."}"#
        let terminal = #"{"type":"turn.failed","error":"Upstream service unavailable"}"#
        #expect(parseCodexError(fromStdout: transient + "\n" + terminal, stderr: "") ==
            .cliError(message: "Upstream service unavailable"))
    }

    // MARK: - extractCodexText & parseCodexTokenUsage

    @Test("extractCodexText returns text only for agent_message events", arguments: [
        (
            #"{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Hello world"}}"#,
            "Hello world"
        ),
        (#"{"type":"item.completed","item":{"id":"item_1","type":"reasoning","text":"thinking"}}"#, nil),
        (#"{"type":"thread.started","thread_id":"abc"}"#, nil),
        (
            #"{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":0,"#
                + #""output_tokens":20,"reasoning_output_tokens":5}}"#,
            nil
        ),
        ("not-json", nil),
    ])
    func extractCodexTextCases(line: String, expected: String?) {
        #expect(extractCodexText(from: line) == expected)
    }

    @Test("parseCodexTokenUsage parses latest turn.completed usage and ignores non-usage lines")
    func parseCodexTokenUsageCases() {
        let line = #"{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":40,"#
            + #""output_tokens":60,"reasoning_output_tokens":5}}"#
        let usage = parseCodexTokenUsage(from: line, durationMs: 1234)
        #expect(usage?.inputTokens == 120)
        #expect(usage?.cachedInputTokens == 40)
        #expect(usage?.outputTokens == 60)
        #expect(usage?.reasoningOutputTokens == 5)
        #expect(usage?.totalTokens == 225)
        #expect(usage?.durationMs == 1234)
        #expect(usage?.totalInputTokens == 160)

        let first = #"{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"#
            + #""output_tokens":5,"reasoning_output_tokens":0}}"#
        let second = #"{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"#
            + #""output_tokens":30,"reasoning_output_tokens":2}}"#
        let latest = parseCodexTokenUsage(from: first + "\n" + second)
        #expect(latest?.inputTokens == 100)
        #expect(latest?.totalTokens == 152)

        #expect(parseCodexTokenUsage(from: #"{"type":"thread.started","thread_id":"abc"}"#) == nil)
        #expect(parseCodexTokenUsage(from: #"{"type":"turn.completed","usage":{}}"#) == nil)
    }

    // MARK: - Shell, Effort, Stdin, and Stream Line Helpers

    @Test("resolveLoginShellPath and runWhich validate paths")
    func shellPathAndWhichHelpers() {
        #expect(CodexCLIInstallation.resolveLoginShellPath(environmentShell: "/bin/sh") == "/bin/sh")
        #expect(CodexCLIInstallation.resolveLoginShellPath(environmentShell: "fish") == "/bin/zsh")
        #expect(CodexCLIInstallation.resolveLoginShellPath(environmentShell: "/tmp/not-a-shell") == "/bin/zsh")
        #expect(CodexCLIInstallation.runWhich("sh")?.contains("/sh") == true)
        #expect(CodexCLIInstallation.runWhich("__nonexistent_codex_xyz__") == nil)
    }

    @Test(
        "run rejects retired local effort before locating a CLI binary",
        arguments: [CodexReasoningEffort.max, .ultra]
    )
    func runRejectsUnsupportedLocalReasoningEffortBeforeLocatingBinary(effort: CodexReasoningEffort) async {
        let runner = CodexCLIRunner()
        defer { runner.cancel() }
        var receivedError: Error?
        do {
            for try await _ in runner.run(prompt: "Hello", reasoningEffort: effort.rawValue) {}
        } catch {
            receivedError = error
        }
        #expect(receivedError as? CodexCLIError == .unsupportedReasoningEffort)
    }

    @Test("local effort validation preserves nil, empty, default, and supported overrides")
    func localEffortValidationPreservesSupportedValues() throws {
        for value in [nil, "", "  ", CodexReasoningEffort.default.cliValue, CodexReasoningEffort.xhigh.rawValue] {
            try CodexReasoningEffort.validateLocalOverride(value)
        }
    }

    @Test("writePromptToStandardInput preserves prompt content")
    func writePromptToStandardInputPreservesPromptContent() {
        let prompt = "  system: 翻译\n\nuser: \(String(repeating: "长文本", count: 4_000))  "
        let pipe = Pipe()
        CodexCLIRunner.writePromptToStandardInput(prompt, pipe: pipe)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        #expect(String(data: data, encoding: .utf8) == prompt)
    }

    @Test("processCodexStdoutLine keeps latest agent message and separates control events")
    func processCodexStdoutLineBehavior() {
        var latestAgentMessage: String?
        var controlLines: [String] = []
        let expectedControl = [
            #"{"type":"item.completed","item":{"type":"reasoning","text":"thinking"}}"#,
            #"{"type":"turn.completed","usage":{"input_tokens":1}}"#,
            "not-json",
        ]
        for line in [
            #"{"type":"item.completed","item":{"type":"agent_message","text":"Draft"}}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"Final"}}"#,
        ] + expectedControl {
            CodexCLIRunner.processCodexStdoutLine(
                line,
                latestAgentMessage: &latestAgentMessage,
                controlLines: &controlLines
            )
        }
        #expect(latestAgentMessage == "Final")
        #expect(controlLines == expectedControl)

        #expect(CodexCLIRunner.terminalAgentMessage(latestAgentMessage: "Final", terminalError: nil) == "Final")
        #expect(CodexCLIRunner.terminalAgentMessage(
            latestAgentMessage: "Final",
            terminalError: CodexCLIError.notLoggedIn
        ) == nil)
        #expect(CodexCLIRunner
            .terminalAgentMessage(latestAgentMessage: "Final", terminalError: CancellationError()) == nil)
    }

    @Test("terminalError prioritizes cancellation, then CLI error, then success")
    func terminalErrorCases() {
        let cancelledSuccess = CodexCLIRunner.terminalError(
            exitCode: 0,
            wasCancelled: true,
            stdoutControlBuffer: "",
            stderrBuffer: ""
        )
        let cancelledFailure = CodexCLIRunner.terminalError(
            exitCode: 1,
            wasCancelled: true,
            stdoutControlBuffer: "",
            stderrBuffer: "Error: not signed in"
        )
        let cliFailure = CodexCLIRunner.terminalError(
            exitCode: 1,
            wasCancelled: false,
            stdoutControlBuffer: "",
            stderrBuffer: "Error: not signed in"
        )
        let success = CodexCLIRunner.terminalError(
            exitCode: 0,
            wasCancelled: false,
            stdoutControlBuffer: "",
            stderrBuffer: ""
        )

        #expect(cancelledSuccess is CancellationError)
        #expect(cancelledFailure is CancellationError)
        #expect(cliFailure as? CodexCLIError == .notLoggedIn)
        #expect(success == nil)
    }
}
