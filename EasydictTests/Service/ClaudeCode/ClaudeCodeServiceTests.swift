//
//  ClaudeCodeServiceTests.swift
//  EasydictTests
//
//  Created by Karl on 2026/04/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

@Suite("ClaudeCodeService", .serialized)
struct ClaudeCodeServiceTests {
    @Test("exposes CLI service contract and factory registration")
    func serviceContractAndFactory() {
        let service = ClaudeCodeService()
        #expect(service.serviceType() == .claudeCode)
        #expect(service.apiKeyRequirement() == .agentCLI)
        #expect(service.hasPrivateAPIKey() == false)
        #expect(service.isStream())
        #expect(!service.name().isEmpty)
        #expect(QueryServiceFactory.shared.service(withTypeId: ServiceType.claudeCode.rawValue) is ClaudeCodeService)
    }

    @Test("legacy empty stored model migrates to the default once, deliberate clears persist")
    func legacyEmptyModelMigration() {
        let service = ClaudeCodeService()
        let modelKey = service.modelKey, migratedKey = service.modelMigratedKey
        let originalModel = Defaults[modelKey], originalMigrated = Defaults[migratedKey]
        defer {
            Defaults[modelKey] = originalModel
            Defaults[migratedKey] = originalMigrated
        }

        Defaults[modelKey] = ""
        Defaults[migratedKey] = false
        _ = ClaudeCodeService()
        #expect(Defaults[modelKey] == ClaudeCodeRunner.defaultModel && Defaults[migratedKey] == true)

        Defaults[modelKey] = ""
        _ = ClaudeCodeService()
        #expect(Defaults[modelKey].isEmpty)
    }

    @Test("delayed configuration callbacks preserve free-form model input")
    func delayedConfigurationCallbacksPreserveFreeFormModel() {
        let service = ClaudeCodeService()
        service.uuid = "test-\(UUID().uuidString)"
        let modelKey = service.modelKey, supportedModelsKey = service.supportedModelsKey
        let originalModel = Defaults[modelKey], originalSupportedModels = Defaults[supportedModelsKey]
        defer {
            Defaults[modelKey] = originalModel
            Defaults[supportedModelsKey] = originalSupportedModels
        }

        let initialSupportedModels = service.supportedModels
        let finalModel = "claude-opus-4-7"
        service.model = finalModel
        service.modelDidChanged("claude-opus")
        service.supportedModelsTextDidChanged("claude-opus, sonnet")
        #expect(service.model == finalModel && service.supportedModels == initialSupportedModels)

        service.model = ""
        service.modelDidChanged(finalModel)
        #expect(service.model.isEmpty && service.supportedModels == initialSupportedModels)
    }
}
