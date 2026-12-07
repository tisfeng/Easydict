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
    // MARK: Internal

    @Test("exposes CLI service contract and factory registration")
    func serviceContractAndFactory() {
        withRestoredLegacyModelKeys { _, _ in
            let service = QueryServiceFactory.shared.service(withTypeId: ServiceType.claudeCode.rawValue)
            #expect(service is ClaudeCodeService && service?.serviceType() == .claudeCode)
            #expect(service?.apiKeyRequirement() == .agentCLI)
        }
    }

    @Test("legacy empty stored model migrates to the default once, deliberate clears persist")
    func legacyEmptyModelMigration() {
        withRestoredLegacyModelKeys { modelKey, migratedKey in
            Defaults[modelKey] = ""
            Defaults[migratedKey] = false
            _ = ClaudeCodeService()
            #expect(Defaults[modelKey] == ClaudeCodeRunner.defaultModel && Defaults[migratedKey])

            Defaults[modelKey] = ""
            _ = ClaudeCodeService()
            #expect(Defaults[modelKey].isEmpty)
        }
    }

    @Test("delayed configuration callbacks preserve free-form model input")
    func delayedConfigurationCallbacksPreserveFreeFormModel() {
        withRestoredLegacyModelKeys { _, _ in
            let service = ClaudeCodeService()
            service.uuid = "test-\(UUID().uuidString)"
            defer { Defaults.reset(service.modelKey, service.supportedModelsKey) }

            let initialSupportedModels = service.supportedModels
            service.model = "claude-opus-4-7"
            service.modelDidChanged("claude-opus")
            service.supportedModelsTextDidChanged("claude-opus, sonnet")
            #expect(service.model == "claude-opus-4-7" && service.supportedModels == initialSupportedModels)

            service.model = ""
            service.modelDidChanged("claude-opus-4-7")
            #expect(service.model.isEmpty && service.supportedModels == initialSupportedModels)
        }
    }

    // MARK: Private

    private func withRestoredLegacyModelKeys(_ body: (Defaults.Key<String>, Defaults.Key<Bool>) -> ()) {
        let modelKey = serivceConfigurationKey(
            .model,
            serviceType: .claudeCode,
            id: "",
            defaultValue: ClaudeCodeRunner.defaultModel
        )
        let migratedKey = Defaults.Key<Bool>("\(modelKey.name)LegacyEmptyMigrated", default: false)
        let hadModel = UserDefaults.standard.object(forKey: modelKey.name) != nil
        let hadMigrated = UserDefaults.standard.object(forKey: migratedKey.name) != nil
        let originalModel = Defaults[modelKey]
        let originalMigrated = Defaults[migratedKey]
        defer {
            if hadModel { Defaults[modelKey] = originalModel } else { Defaults.reset(modelKey) }
            if hadMigrated { Defaults[migratedKey] = originalMigrated } else { Defaults.reset(migratedKey) }
        }
        body(modelKey, migratedKey)
    }
}
