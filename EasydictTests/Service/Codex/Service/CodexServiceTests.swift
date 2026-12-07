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
import Testing

// MARK: - CodexServiceTests

@Suite("CodexService", .serialized)
struct CodexServiceTests {
    @Test("exposes service contract, factory registration, and reasoning effort CLI values")
    func serviceContractAndEffortOptions() {
        let service = CodexService()
        #expect(service.serviceType() == .codexCLI)
        #expect(service.apiKeyRequirement() == .agentCLI)
        #expect(service.hasPrivateAPIKey() == false)
        #expect(service.isStream())
        #expect(!service.name().isEmpty)
        #expect(QueryServiceFactory.shared.service(withTypeId: ServiceType.codexCLI.rawValue) is CodexService)

        #expect(CodexReasoningEffort.localOptions == [.default, .low, .medium, .high, .xhigh])
        #expect(!CodexReasoningEffort.localOptions.contains(.max))
        #expect(!CodexReasoningEffort.localOptions.contains(.ultra))
        #expect(CodexReasoningEffort.default.cliValue == nil)
        for (effort, cliValue) in [
            (CodexReasoningEffort.low, "low"),
            (.medium, "medium"),
            (.high, "high"),
            (.xhigh, "xhigh"),
        ] {
            #expect(effort.cliValue == cliValue)
        }
    }

    @Test("Local reasoning options follow the selected live model, including default and Max")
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

    @Test("current model interface follows the active mode without rewriting saved selections")
    func currentModelInterfaceFollowsActiveMode() {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        let streamService: StreamService = service
        let modeKey = CodexAccessMode.key(uuid: uuid)
        let managedModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)
        let localModelsKey = service.validModelsKey
        defer { Defaults.reset(modeKey, managedModelKey, localModelKey, localModelsKey) }

        let bundledModels = CodexRuntime.bundledModelNames
        guard let bundledModel = bundledModels.first else {
            Issue.record("Expected bundled Codex models")
            return
        }

        let retiredManagedModel = "gpt-5.4-mini-retired"
        let localModel = "my-local-codex"
        Defaults[managedModelKey] = retiredManagedModel
        Defaults[localModelKey] = localModel
        Defaults[localModelsKey] = [localModel, "other-local-codex"]
        Defaults[modeKey] = .managed

        #expect(streamService.model == CodexServiceConfig(uuid: uuid).model)
        #expect(streamService.model == retiredManagedModel)
        #expect(streamService.validModels == bundledModels)
        #expect(Defaults[managedModelKey] == retiredManagedModel)

        streamService.model = bundledModel
        #expect(Defaults[managedModelKey] == bundledModel)
        #expect(Defaults[localModelKey] == localModel)

        streamService.model = "untrusted-managed-model"
        #expect(Defaults[managedModelKey] == bundledModel)

        Defaults[modeKey] = .localCLI
        let secondService = CodexService()
        secondService.uuid = uuid
        #expect(streamService.model == localModel)
        #expect(secondService.model == localModel)
        #expect(streamService.validModels == [localModel, "other-local-codex"])

        streamService.model = "updated-local-codex"
        #expect(Defaults[localModelKey] == "updated-local-codex")
        #expect(Defaults[managedModelKey] == bundledModel)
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
        defer {
            service.cancelSubscribers()
            Defaults.reset(modeKey, managedModelKey, localModelKey)
        }

        Defaults[modeKey] = .localCLI
        Defaults[localModelKey] = "first-local-model"
        Defaults[managedModelKey] = CodexRuntime.defaultModel
        service.setupCodexSubscribers()

        let updates = ServiceUpdateRecorder()
        let expectedServiceType = service.serviceTypeWithUniqueIdentifier()
        let observer = NotificationCenter.default
            .addObserver(forName: .serviceHasUpdated, object: nil, queue: nil) { notification in
                guard notification.userInfo?[UserInfoKey.serviceType] as? String == expectedServiceType else { return }
                updates.append(
                    autoQuery: notification.userInfo?[UserInfoKey.autoQuery] as? Bool ?? false,
                    wasPostedOnMainThread: Thread.isMainThread
                )
            }
        defer { NotificationCenter.default.removeObserver(observer) }

        Defaults[localModelKey] = "second-local-model"
        try await Task.sleep(for: .milliseconds(100))
        #expect(!updates.isEmpty && updates.containsAutoQuery && updates.allPostedOnMainThread)

        updates.clear()
        Defaults[modeKey] = .managed
        try await Task.sleep(for: .milliseconds(100))
        updates.clear()
        let differentManagedModel = CodexRuntime.bundledModelNames.first { $0 != Defaults[managedModelKey] }
        #expect(differentManagedModel != nil)
        guard let differentManagedModel else { return }
        Defaults[managedModelKey] = differentManagedModel
        try await Task.sleep(for: .milliseconds(100))
        #expect(!updates.isEmpty && !updates.containsAutoQuery && updates.allPostedOnMainThread)

        // Both defaults publishers deliver on the next main-queue turn; the queued local
        // event must re-check the mode and not auto-query after switching to managed mode.
        updates.clear()
        Defaults[modeKey] = .localCLI
        try await Task.sleep(for: .milliseconds(100))
        updates.clear()
        Defaults[localModelKey] = "third-local-model"
        Defaults[modeKey] = .managed
        try await Task.sleep(for: .milliseconds(100))

        #expect(!updates.isEmpty && updates.allPostedOnMainThread && !updates.containsAutoQuery)
    }
}

// MARK: - ServiceUpdateRecorder

private final class ServiceUpdateRecorder: @unchecked Sendable {
    // MARK: Internal

    var isEmpty: Bool { lock.withLock { updates.isEmpty } }
    var containsAutoQuery: Bool { lock.withLock { updates.contains { $0.autoQuery } } }
    var allPostedOnMainThread: Bool { lock.withLock { updates.allSatisfy(\.wasPostedOnMainThread) } }

    func append(autoQuery: Bool, wasPostedOnMainThread: Bool) {
        lock.withLock { updates.append((autoQuery, wasPostedOnMainThread)) }
    }

    func clear() { lock.withLock { updates.removeAll() } }

    // MARK: Private

    private let lock = NSLock()
    private var updates: [(autoQuery: Bool, wasPostedOnMainThread: Bool)] = []
}
