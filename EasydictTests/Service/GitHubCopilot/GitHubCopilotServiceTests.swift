//
//  GitHubCopilotServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/09/27.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - GitHubCopilotServiceTests

@Suite("GitHubCopilotService", .serialized)
struct GitHubCopilotServiceTests {
    @Test("exposes CLI-backed service contract and factory registration")
    func serviceContractAndFactory() {
        let service = GitHubCopilotService()
        #expect(service.serviceType() == .gitHubCopilot)
        #expect(service.apiKeyRequirement() == .agentCLI)
        #expect(service.hasPrivateAPIKey() == false && service.isStream())
        #expect(service.observeKeys.isEmpty && !service.name().isEmpty)
        #expect(QueryServiceFactory.shared
            .service(withTypeId: ServiceType.gitHubCopilot.rawValue) is GitHubCopilotService)
    }

    @Test("translation and catalog isolation follow the installed CLI options")
    func sessionArguments() {
        let common = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        let legacy = GitHubCopilotEnvironment.capabilities(help: "  --no-remote\n  --no-remote-export")
        let current = GitHubCopilotEnvironment.capabilities(help: "  --sync-session[=<on|off>]\n  --acp")
        #expect(legacy.isolationArguments == common + ["--no-remote", "--no-remote-export"] && !legacy.supportsACP)
        #expect(current.isolationArguments == common + ["--sync-session=off"] && current.supportsACP)
        for isolation in [legacy.isolationArguments, current.isolationArguments] {
            let arguments = GitHubCopilotRunner.buildArguments(
                prompt: "hello", model: "", effort: nil, isolationArguments: isolation, logDirectoryPath: "/tmp"
            )
            #expect(arguments.suffix(2) == ["--available-tools", GitHubCopilotRunner.disabledToolsSentinel])
            #expect(isolation.allSatisfy(arguments.contains))
        }
    }

    @Test("only model and reasoning selection errors suggest refreshing models")
    func modelRecoveryHint() {
        let startup = "error: --no-remote was removed."
        #expect(parseGitHubCopilotError(fromStdout: "", stderr: startup).errorDescription == startup)
        for message in [
            #"Error: Model "example" from --model flag is not available."#,
            #"Execution failed: Model "example" is not available."#,
            "error: invalid value 'invalid' for '--reasoning-effort <level>'",
            "Invalid modelId 'gpt-4.1': not one of this session's models.",
            "Request session.model.setReasoningEffort failed with message: This model does not support reasoning_effort configuration.",
        ] {
            #expect(classifyGitHubCopilotError(message: message) == .modelUnavailable(message: message))
        }
    }

    @Test("ACP parser filters startup info chunks, extracts real deltas, and flags tool calls")
    func acpParserContracts() {
        func parse(_ json: String) -> GitHubCopilotACPParser.Message? {
            GitHubCopilotACPParser.parseMessage(Data(json.utf8))
        }

        let startupNotice = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","#
            + #""update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Info: Disabled tools"}}}}"#
        if case .ignored = parse(startupNotice) {} else {
            Issue.record("Expected startup notice without messageId to be ignored")
        }

        let realChunk = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","#
            + #""update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"你好"}}}}"#
        if case let .sessionTextDelta(sid, delta) = parse(realChunk) {
            #expect(sid == "s1" && delta == "你好")
        } else {
            Issue.record("Expected real text delta with messageId")
        }

        let toolCall = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","#
            + #""update":{"sessionUpdate":"tool_call","toolCallId":"t1"}}}"#
        if case let .sessionUnexpectedToolUse(sid) = parse(toolCall) {
            #expect(sid == "s1")
        } else {
            Issue.record("Expected tool_call to flag unexpectedToolUse")
        }

        let permReq = #"{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s1"}}"#
        if case let .serverRequest(_, method, sid) = parse(permReq) {
            #expect(method == "session/request_permission" && sid == "s1")
        } else {
            Issue.record("Expected serverRequest for permission prompt")
        }

        #expect(GitHubCopilotACPParser.validatePromptCompletion(stopReason: "cancelled", didYieldText: true)
            is CancellationError)
        #expect(GitHubCopilotACPParser.validatePromptCompletion(stopReason: "end_turn", didYieldText: true) == nil)
        #expect(GitHubCopilotACPParser.validatePromptCompletion(stopReason: "end_turn", didYieldText: false)
            is GitHubCopilotACPFallbackError)
        #expect(GitHubCopilotACPParser.validatePromptCompletion(stopReason: "max_tokens", didYieldText: true)
            is GitHubCopilotError)
    }

    @Test("single-pass GitHubCopilotStreamState handles deltas, fallback, tool guard, error, and usage")
    func streamStateAccumulation() {
        var state = GitHubCopilotStreamState()
        let decoder = JSONDecoder()

        let deltaAction = state.consume(
            line: #"{"type":"assistant.message_delta","data":{"deltaContent":"Hi"}}"#,
            decoder: decoder
        )
        #expect(deltaAction == .delta("Hi") && state.didYieldText)

        let msgAction = state.consume(
            line: #"{"type":"assistant.message","data":{"content":"Hi there","toolRequests":null}}"#,
            decoder: decoder
        )
        #expect(msgAction == .none && state.fallbackMessage == "Hi there")

        let toolAction = state.consume(
            line: #"{"type":"assistant.message","data":{"toolRequests":[{"name":"bash"}]}}"#,
            decoder: decoder
        )
        #expect(toolAction == .unexpectedToolUse)

        _ = state.consume(
            line: #"{"type":"result","exitCode":0,"usage":{"premiumRequests":1.0,"sessionDurationMs":900,"totalApiDurationMs":400}}"#,
            decoder: decoder
        )
        #expect(state.usage?.premiumRequests == 1.0 && state.usage?.sessionDurationMs == 900)

        var errState = GitHubCopilotStreamState()
        _ = errState.consume(
            line: #"{"type":"session.error","data":{"error":"not logged in"}}"#,
            decoder: decoder
        )
        #expect(errState.resolveError(stderr: "ignored") == .notLoggedIn)
    }

    @Test("local Copilot CLI returns available models through the catalog", .tags(.requiresLocalEnvironment))
    func validatesLocalCopilotCatalog() async throws {
        let snapshot = try await GitHubCopilotModelCatalog.load()
        #expect(snapshot.models.contains { !$0.id.isEmpty && $0.isAvailable })
    }

    @Test("local Copilot CLI translates through the real service path", .tags(.requiresLocalEnvironment))
    func validatesLocalCopilotTranslation() async {
        let result = await GitHubCopilotService().validate()
        #expect(
            result.error == nil,
            "GitHub Copilot validation failed: \(result.error?.localizedDescription ?? "unknown error")"
        )
        #expect(result.translatedText?.isEmpty == false)
    }
}
