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
            #"{"type":"turn.completed"}"#,
        ]
        let result = try CodexConnectionCheck.result(translationOutput(lines: lines), durationMs: 12)
        #expect(result.text == "你好")
    }

    @Test("rejects turns with tool activity, nonzero exit, or missing terminal completion")
    func rejectsInvalidExecutionOutputs() {
        let toolOutput = translationOutput(lines: [
            #"{"type":"thread.started"}"#, #"{"type":"turn.started"}"#,
            #"{"type":"item.started","item":{"type":"command_execution"}}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}"#,
            #"{"type":"turn.completed"}"#,
        ])
        let nonterminalOutput = translationOutput(lines: [
            #"{"type":"thread.started"}"#, #"{"type":"turn.started"}"#,
            #"{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}"#,
        ])
        let failedOutput = translationOutput(
            exitCode: 1,
            lines: [#"{"type":"turn.completed"}"#],
            stderr: "request failed"
        )

        #expect(throws: CodexServiceError.invalidResponse) { try CodexConnectionCheck.result(toolOutput) }
        #expect(throws: CodexServiceError.invalidResponse) { try CodexConnectionCheck.result(nonterminalOutput) }
        #expect(throws: (any Error).self) { try CodexConnectionCheck.result(failedOutput) }
    }

    @Test("distinguishes the exact signed-out status from Keychain and auth failures")
    func statusClassificationPreservesKeychainFailure() throws {
        #expect(try CodexConnectionCheck.isSignedIn(statusOutput(exitCode: 1, text: "Not logged in")) == false)
        #expect(throws: CodexServiceError.keychainUnavailable) {
            try CodexConnectionCheck.isSignedIn(statusOutput(exitCode: 1, text: "Keychain access denied"))
        }
        #expect(throws: CodexServiceError.authenticationFailed) {
            try CodexConnectionCheck.isSignedIn(statusOutput(exitCode: 0, text: "Not logged in"))
        }
    }

    @Test("managed authentication failures direct users to the app sign-in flow")
    func authenticationFailureUsesManagedLoginGuidance() {
        let output = translationOutput(
            exitCode: 1,
            lines: [#"{"type":"turn.failed","error":"Not logged in. Please run codex login."}"#]
        )
        do {
            _ = try CodexConnectionCheck.result(output)
            Issue.record("Expected managed authentication failure")
        } catch {
            #expect(error as? CodexServiceError == .loginRequired)
            let message = error.localizedDescription
            #expect(message.localizedCaseInsensitiveContains("ChatGPT"))
            #expect(!message.localizedCaseInsensitiveContains("codex login"))
        }
    }

    @Test("unconfirmed managed process failures preserve their original classification")
    func unconfirmedProcessFailuresDoNotRequireLogin() {
        let cases: [(CodexCommandProcess.Output, ManagedFailureExpectation)] = [
            (
                translationOutput(exitCode: 1, lines: [#"{"type":"turn.failed","error":"authentication_failed"}"#]),
                .managed(.authenticationFailed)
            ),
            (
                translationOutput(exitCode: 1, lines: [#"{"type":"turn.failed","error":"unauthorized"}"#]),
                .managed(.authenticationFailed)
            ),
            (
                translationOutput(exitCode: 1, lines: [], stderr: "Keychain access denied during authentication"),
                .managed(.keychainUnavailable)
            ),
            (
                translationOutput(exitCode: 1, lines: [], stderr: "Network connection unavailable"),
                .local(.cliError(message: "Network connection unavailable"))
            ),
            (
                translationOutput(exitCode: 1, lines: [#"{"type":"turn.failed","error":"rate limit exceeded"}"#]),
                .local(.quotaExceeded(message: "rate limit exceeded"))
            ),
        ]
        for (output, expected) in cases {
            do {
                _ = try CodexConnectionCheck.result(output)
                Issue.record("Expected process failure")
            } catch {
                switch expected {
                case let .managed(expectedError): #expect(error as? CodexServiceError == expectedError)
                case let .local(expectedError): #expect(error as? CodexCLIError == expectedError)
                }
            }
        }
    }
}

// MARK: - ManagedFailureExpectation

private enum ManagedFailureExpectation {
    case managed(CodexServiceError)
    case local(CodexCLIError)
}

private func translationOutput(exitCode: Int32 = 0, lines: [String], stderr: String = "") -> CodexCommandProcess
    .Output {
    CodexCommandProcess.Output(
        exitCode: exitCode,
        stdout: Data((lines.joined(separator: "\n") + "\n").utf8),
        stderr: Data(stderr.utf8)
    )
}

private func statusOutput(exitCode: Int32, text: String) -> CodexCommandProcess.Output {
    CodexCommandProcess.Output(exitCode: exitCode, stdout: Data(text.utf8), stderr: Data())
}
