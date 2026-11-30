//
//  GitHubCopilotServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/09/27.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import Testing

@testable import Easydict

// MARK: - GitHubCopilotServiceTests

@Suite("GitHubCopilotService", .serialized)
struct GitHubCopilotServiceTests {
    @Test("service exposes its CLI-backed translation contract")
    func serviceContract() {
        let service = GitHubCopilotService()

        #expect(service.serviceType() == .gitHubCopilot)
        #expect(service.apiKeyRequirement() == .agentCLI)
        #expect(service.hasPrivateAPIKey() == false)
        #expect(service.isStream())
        #expect(service.observeKeys.isEmpty)
        #expect(!service.name().isEmpty)
    }

    @Test("service is registered in the query service factory")
    func factoryRegistration() {
        let service = QueryServiceFactory.shared.service(
            withTypeId: ServiceType.gitHubCopilot.rawValue
        )

        #expect(service is GitHubCopilotService)
    }

    @Test("translation and catalog isolation follow the installed CLI options")
    func sessionArguments() {
        let common = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        let legacy = GitHubCopilotEnvironment.isolationArguments(help: "  --no-remote\n  --no-remote-export")
        let current = GitHubCopilotEnvironment.isolationArguments(help: "  --sync-session[=<on|off>]")
        #expect(legacy == common + ["--no-remote", "--no-remote-export"])
        #expect(current == common + ["--sync-session=off"])
        for isolation in [legacy, current] {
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
        ] {
            #expect(parseGitHubCopilotError(fromStdout: "", stderr: message) == .modelUnavailable(message: message))
        }
    }

    @Test("local Copilot CLI returns available models through the catalog", .tags(.requiresLocalEnvironment))
    func validatesLocalCopilotCatalog() async throws {
        let snapshot = try await GitHubCopilotModelCatalog.load()
        #expect(snapshot.models.contains { !$0.id.isEmpty && $0.isAvailable })
    }

    @Test("local Copilot CLI translates through the real service path", .tags(.requiresLocalEnvironment))
    func validatesLocalCopilotTranslation() async {
        let service = GitHubCopilotService()
        let result = await service.validate()

        #expect(
            result.error == nil,
            "GitHub Copilot validation failed: \(result.error?.localizedDescription ?? "unknown error")"
        )
        #expect(result.translatedText?.isEmpty == false)
    }
}
