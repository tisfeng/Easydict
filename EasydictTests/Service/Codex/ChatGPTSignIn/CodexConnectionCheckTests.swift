//
//  CodexConnectionCheckTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CodexConnectionCheckTests

/// Verifies the managed parser accepts only a completed text-only terminal turn.
@Suite("Codex connection check")
struct CodexConnectionCheckTests {
    @Test("accepts completed text turns with or without retry diagnostics", arguments: [
        nil,
        #"{"type":"error","message":"Reconnecting"}"#,
        #"{"type":"item.completed","item":{"type":"error","message":"Reconnecting"}}"#,
    ])
    func acceptsCompletedTextTurn(diagnosticLine: String?) throws {
        var lines = [#"{"type":"thread.started"}"#]
        if let diagnosticLine { lines.append(diagnosticLine) }
        lines += [
            #"{"type":"turn.started"}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}"#,
            #"{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":40,"#
                + #""output_tokens":60,"reasoning_output_tokens":5}}"#,
        ]
        let result = try CodexConnectionCheck.result(cliOutput(lines: lines), durationMs: 12)
        #expect(result.text == "你好" && result.usage?.totalInputTokens == 160)
        #expect(result.usage?.totalTokens == 225 && result.usage?.durationMs == 12)
    }

    @Test("rejects turns with tool activity, nonzero exit, or missing terminal completion")
    func rejectsInvalidExecutionOutputs() {
        let toolOutput = cliOutput(lines: [
            #"{"type":"thread.started"}"#, #"{"type":"turn.started"}"#,
            #"{"type":"item.started","item":{"type":"command_execution"}}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}"#,
            #"{"type":"turn.completed"}"#,
        ])
        let nonterminalOutput = cliOutput(lines: [
            #"{"type":"thread.started"}"#, #"{"type":"turn.started"}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}"#,
        ])
        let validLines = [
            #"{"type":"thread.started"}"#, #"{"type":"turn.started"}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}"#,
            #"{"type":"turn.completed"}"#,
        ]
        #expect(throws: CodexServiceError.invalidResponse) { try CodexConnectionCheck.result(toolOutput) }
        #expect(throws: CodexServiceError.invalidResponse) { try CodexConnectionCheck.result(nonterminalOutput) }
        #expect(throws: CodexCLIError.cliError(message: "failed")) {
            try CodexConnectionCheck.result(cliOutput(exitCode: 1, lines: validLines, stderr: "failed"))
        }
    }

    @Test("distinguishes exact signed-out status from Keychain and auth failures")
    func statusClassificationPreservesKeychainFailure() throws {
        #expect(try CodexConnectionCheck.isSignedIn(statusOutput(exitCode: 1, text: "Not logged in")) == false)
        #expect(throws: CodexServiceError.keychainUnavailable) {
            try CodexConnectionCheck.isSignedIn(statusOutput(exitCode: 1, text: "Keychain access denied"))
        }
        #expect(throws: CodexServiceError.authenticationFailed) {
            try CodexConnectionCheck.isSignedIn(statusOutput(exitCode: 0, text: "Not logged in"))
        }
    }

    @Test("managed authentication failures direct users to ChatGPT sign-in")
    func authenticationFailureUsesManagedLoginGuidance() {
        let output = cliOutput(
            exitCode: 1,
            lines: [#"{"type":"turn.failed","error":"Not logged in. Please run codex login."}"#]
        )
        let error = #expect(throws: CodexServiceError.self) { try CodexConnectionCheck.result(output) }
        #expect(error == .loginRequired)
        let message = error?.localizedDescription ?? ""
        #expect(message.localizedCaseInsensitiveContains("ChatGPT") && !message
            .localizedCaseInsensitiveContains("codex login"))
    }

    @Test("unconfirmed failures and parser precedence preserve original classification")
    func unconfirmedFailuresAndParserClassification() {
        let authJSON = #"{"type":"turn.failed","error":{"message":"Unauthorized","code":"unauthorized"}}"#
        let quotaJSON = #"{"type":"turn.failed","error":{"message":"Rate limit exceeded","type":"rate_limit_error"}}"#
        #expect(throws: CodexServiceError.authenticationFailed) {
            try CodexConnectionCheck.result(cliOutput(exitCode: 1, lines: [authJSON]))
        }
        #expect(throws: CodexServiceError.keychainUnavailable) {
            try CodexConnectionCheck.result(cliOutput(exitCode: 1, stderr: "Keychain access denied"))
        }
        #expect(throws: CodexCLIError.quotaExceeded(message: "Rate limit exceeded")) {
            try CodexConnectionCheck.result(cliOutput(exitCode: 1, lines: [quotaJSON]))
        }
        #expect(throws: CodexCLIError.cliError(message: "Upstream unavailable")) {
            try CodexConnectionCheck.result(cliOutput(exitCode: 1, lines: [
                #"{"type":"item.completed","item":{"type":"agent_message","text":"HTTP 401 unauthorized"}}"#,
                #"{"type":"error","message":"Reconnecting..."}"#,
                #"{"type":"turn.failed","error":"Upstream unavailable"}"#,
            ]))
        }
        #expect(throws: CodexCLIError.cliError(message: "Network unavailable")) {
            try CodexConnectionCheck.result(cliOutput(
                exitCode: 1,
                stderr: "Reading additional input from stdin...\nNetwork unavailable"
            ))
        }
    }

    @Test("parseCodexTokenUsage prefers latest turn.completed and returns nil on empty usage")
    func parseCodexTokenUsageBoundaries() {
        let first = #"{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}"#
        let second = #"{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"#
            + #""output_tokens":30,"reasoning_output_tokens":2}}"#
        let latest = parseCodexTokenUsage(from: first + "\n" + second)
        #expect(latest?.inputTokens == 100 && latest?.totalTokens == 152)
        #expect(parseCodexTokenUsage(from: #"{"type":"turn.completed","usage":{}}"#) == nil)
        #expect(parseCodexTokenUsage(from: #"{"type":"thread.started"}"#) == nil)
    }
}

private func cliOutput(exitCode: Int32 = 0, lines: [String] = [], stderr: String = "") -> CodexCommandProcess.Output {
    CodexCommandProcess.Output(
        exitCode: exitCode,
        stdout: Data((lines.joined(separator: "\n") + "\n").utf8),
        stderr: Data(stderr.utf8)
    )
}

private func statusOutput(exitCode: Int32, text: String) -> CodexCommandProcess.Output {
    CodexCommandProcess.Output(exitCode: exitCode, stdout: Data(text.utf8), stderr: Data())
}
