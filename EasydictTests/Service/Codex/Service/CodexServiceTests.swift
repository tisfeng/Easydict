//
//  CodexServiceTests.swift
//  EasydictTests
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
import os
import Testing

// MARK: - CodexServiceTests

@Suite("CodexService", .serialized)
struct CodexServiceTests {
    @Test("exposes service contract, factory registration, and reasoning effort options")
    func serviceContractAndEffortOptions() {
        let service = QueryServiceFactory.shared.service(withTypeId: ServiceType.codexCLI.rawValue)
        #expect(service is CodexService && service?.serviceType() == .codexCLI && service?
            .apiKeyRequirement() == .agentCLI)
        #expect(CodexReasoningEffort.localOptions == [.default, .low, .medium, .high, .xhigh])
        #expect(CodexReasoningEffort.default.cliValue == nil)
    }

    @Test("local reasoning options follow selected live model and validate overrides")
    func localModelReasoningCapabilities() {
        let models: [CodexAppServer.LocalModel] = [
            .init(
                identifier: "vision-fast",
                isDefault: true,
                inputModalities: ["text", "image"],
                efforts: [.low, .high, .max]
            ),
            .init(identifier: "other", isDefault: false, inputModalities: ["text"], efforts: [.medium]),
        ]
        #expect(CodexServiceConfig.reasoningEfforts(mode: .localCLI, model: "", localModels: models) == [
            .default,
            .low,
            .high,
            .max,
        ])
        #expect(CodexServiceConfig.reasoningEfforts(mode: .localCLI, model: "other", localModels: models) == [
            .default,
            .medium,
        ])
        #expect(CodexServiceConfig
            .reasoningEfforts(mode: .localCLI, model: "missing", localModels: models) == [.default])
        #expect(CodexServiceConfig.compatibleLocalEffort(.high, model: "vision-fast", models: models) == .high)
        #expect(CodexServiceConfig.compatibleLocalEffort(.ultra, model: "vision-fast", models: models) == .default)
        #expect(CodexServiceConfig.compatibleLocalEffort(.low, model: "missing", models: models) == .low)
        #expect(CodexServiceConfig.compatibleLocalEffort(.high, model: "vision-fast", models: []) == .high)
        #expect(throws: CodexCLIError.self) {
            try CodexReasoningEffort.validateLocalOverride("minimal", supportedEfforts: models[0].efforts)
        }
        #expect(throws: Never.self) {
            try CodexReasoningEffort.validateLocalOverride("max", supportedEfforts: models[0].efforts)
        }
    }

    @Test("resolvedTurnEffort transparently substitutes inherited local minimal with low")
    func resolvedTurnEffortSubstitutesInheritedMinimalWithLow() {
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: nil,
                threadResponse: ["reasoningEffort": "minimal"],
                configuredEffort: nil,
                isLocalCLI: true
            ) == "low"
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: nil,
                threadResponse: ["reasoningEffort": NSNull()],
                configuredEffort: "minimal",
                isLocalCLI: true
            ) == "low"
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: nil,
                threadResponse: ["reasoningEffort": "high"],
                configuredEffort: "minimal",
                isLocalCLI: true
            ) == nil
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: "high",
                threadResponse: ["reasoningEffort": "minimal"],
                configuredEffort: "minimal",
                isLocalCLI: true
            ) == "high"
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: nil,
                threadResponse: ["reasoningEffort": "minimal"],
                configuredEffort: "minimal",
                isLocalCLI: false
            ) == nil
        )
        #expect(
            CodexAppServer.configuredReasoningEffort(
                in: ["config": ["model_reasoning_effort": "minimal"]]
            ) == "minimal"
        )
    }

    @Test("mode configuration preserves retired selections, validates catalog efforts, and routes writes")
    func currentModelInterfaceAndConfigPersistence() throws {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        let streamService: StreamService = service
        let modeKey = CodexAccessMode.key(uuid: uuid)
        let managedModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
        let managedEffortKey = CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)
        let localEffortKey = CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)
        let localModelsKey = service.validModelsKey
        defer {
            Defaults.reset(modeKey, managedModelKey, managedEffortKey, localModelKey, localEffortKey, localModelsKey)
        }

        let bundledModels = CodexRuntime.bundledModelNames
        let bundledModel = try #require(bundledModels.first)
        Defaults[managedModelKey] = "gpt-5.4-mini-retired"; Defaults[managedEffortKey] = .ultra
        Defaults[localModelKey] = "my-local-codex"; Defaults[localEffortKey] = .max
        Defaults[localModelsKey] = ["my-local-codex", "other-local-codex"]; Defaults[modeKey] = .managed

        #expect(streamService.model == "gpt-5.4-mini-retired" && streamService.validModels == bundledModels)
        #expect(CodexServiceConfig(uuid: uuid).effort == .ultra)
        streamService.model = bundledModel
        streamService.model = "untrusted-managed-model"
        #expect(Defaults[managedModelKey] == bundledModel && Defaults[localModelKey] == "my-local-codex")
        #expect(CodexServiceConfig.reasoningEfforts(mode: .managed, model: "gpt-5.5") == [
            .default,
            .low,
            .medium,
            .high,
            .xhigh,
        ])
        #expect(CodexServiceConfig.reasoningEfforts(mode: .localCLI, model: "gpt-6-astra") == [.default])

        Defaults[modeKey] = .localCLI
        #expect(streamService.model == "my-local-codex" && CodexServiceConfig(uuid: uuid).effort == .max)
        #expect(streamService.validModels == ["my-local-codex", "other-local-codex"])
        streamService.model = "updated-local-codex"
        #expect(Defaults[localModelKey] == "updated-local-codex" && Defaults[managedModelKey] == bundledModel)
    }

    @MainActor
    @Test("queued local model update cannot auto-query after switching to managed mode")
    func queuedLocalModelUpdateCannotAutoQueryAfterModeSwitch() async throws {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        let modeKey = CodexAccessMode.key(uuid: uuid)
        let managedModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)
        defer { service.cancelSubscribers(); Defaults.reset(modeKey, managedModelKey, localModelKey) }

        Defaults[modeKey] = .localCLI
        Defaults[localModelKey] = "first-local-model"
        Defaults[managedModelKey] = CodexRuntime.defaultModel
        service.setupCodexSubscribers()

        let updates = OSAllocatedUnfairLock(initialState: [(autoQuery: Bool, onMain: Bool)]())
        let expectedServiceType = service.serviceTypeWithUniqueIdentifier()
        let observer = NotificationCenter.default
            .addObserver(forName: .serviceHasUpdated, object: nil, queue: nil) { note in
                guard note.userInfo?[UserInfoKey.serviceType] as? String == expectedServiceType else { return }
                let autoQuery = note.userInfo?[UserInfoKey.autoQuery] as? Bool ?? false
                updates.withLock { $0.append((autoQuery, Thread.isMainThread)) }
            }
        defer { NotificationCenter.default.removeObserver(observer) }

        Defaults[localModelKey] = "second-local-model"
        try await waitUntil { updates.withLock { $0.contains { $0.autoQuery } } }
        #expect(updates.withLock { $0.allSatisfy(\.onMain) })

        updates.withLock { $0.removeAll() }
        Defaults[modeKey] = .managed
        try await waitUntil { updates.withLock { !$0.isEmpty } }
        updates.withLock { $0.removeAll() }
        let alternateManaged = try #require(CodexRuntime.bundledModelNames.first { $0 != Defaults[managedModelKey] })
        Defaults[managedModelKey] = alternateManaged
        try await waitUntil { updates.withLock { !$0.isEmpty } }
        #expect(updates.withLock { $0.allSatisfy { !$0.autoQuery && $0.onMain } })

        updates.withLock { $0.removeAll() }
        Defaults[modeKey] = .localCLI
        try await waitUntil { updates.withLock { !$0.isEmpty } }
        updates.withLock { $0.removeAll() }
        Defaults[localModelKey] = "third-local-model"
        Defaults[modeKey] = .managed
        try await waitUntil { updates.withLock { !$0.isEmpty } }
        #expect(updates.withLock { $0.allSatisfy { !$0.autoQuery && $0.onMain } })
    }
}
