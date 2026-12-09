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
        #expect(CodexServiceConfig.reasoningEfforts(model: "", localModels: models) == [
            .default,
            .low,
            .high,
            .max,
        ])
        #expect(CodexServiceConfig.reasoningEfforts(model: "other", localModels: models) == [
            .default,
            .medium,
        ])
        #expect(CodexServiceConfig.reasoningEfforts(model: "missing", localModels: models) == [.default])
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
                configuredEffort: nil
            ) == "low"
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: nil,
                threadResponse: ["reasoningEffort": NSNull()],
                configuredEffort: "minimal"
            ) == "low"
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: nil,
                threadResponse: ["reasoningEffort": "high"],
                configuredEffort: "minimal"
            ) == nil
        )
        #expect(
            CodexAppServer.resolvedTurnEffort(
                explicitEffort: "high",
                threadResponse: ["reasoningEffort": "minimal"],
                configuredEffort: "minimal"
            ) == "high"
        )
        #expect(
            CodexAppServer.configuredReasoningEffort(
                in: ["config": ["model_reasoning_effort": "minimal"]]
            ) == "minimal"
        )
    }

    @Test("local configuration persists model and effort updates and notifies autoQuery on main thread")
    @MainActor
    func localModelConfigurationAndAutoQuery() async throws {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        let streamService: StreamService = service
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid)
        let localEffortKey = CodexServiceConfig.effortKey(uuid: uuid)
        let localModelsKey = service.validModelsKey
        defer {
            service.cancelSubscribers()
            Defaults.reset(localModelKey, localEffortKey, localModelsKey)
        }

        Defaults[localModelKey] = "my-local-codex"
        Defaults[localEffortKey] = .max
        Defaults[localModelsKey] = ["my-local-codex", "other-local-codex"]

        #expect(streamService.model == "my-local-codex")
        #expect(CodexServiceConfig(uuid: uuid).effort == .max)
        #expect(streamService.validModels == ["my-local-codex", "other-local-codex"])
        #expect(CodexServiceConfig.reasoningEfforts(model: "gpt-6-astra") == [.default])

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

        streamService.model = "updated-local-codex"
        #expect(Defaults[localModelKey] == "updated-local-codex")
        try await waitUntil { updates.withLock { $0.contains { $0.autoQuery } } }
        #expect(updates.withLock { $0.allSatisfy(\.onMain) })
    }

    @Test("retired managed mode blocks execution before invoking local CLI")
    func retiredManagedModeFailsSafely() async {
        let service = CodexService()
        let uuid = "retired-\(UUID().uuidString)"
        service.uuid = uuid
        let modeKeyName = CodexConfigMigration.accessModeKeyName(uuid: uuid)
        UserDefaults.standard.set("managed", forKey: modeKeyName)
        defer {
            service.cancelStream()
            UserDefaults.standard.removeObject(forKey: modeKeyName)
        }

        let error = await #expect(throws: QueryError.self) {
            for try await _ in service.contentStreamTranslate("Hello", from: .english, to: .simplifiedChinese) {}
        }
        #expect(error?.message == CodexServiceError.managedModeRetired.localizedDescription)
    }
}
