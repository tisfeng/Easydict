//
//  CodexRequestCoordinatorTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - CodexRequestCoordinatorTests

/// Verifies registrations are isolated by service ID, mode, and account activity.
@Suite("Codex request coordinator", .serialized)
struct CodexRequestCoordinatorTests {
    @Test("model invalidation only cancels matching UUID and access mode")
    func modelInvalidationIsScopedToUUIDAndMode() async throws {
        let coordinator = CodexRequestCoordinator()
        let managedUUID = UUID().uuidString, localUUID = UUID().uuidString, otherManagedUUID = UUID().uuidString
        installConfiguration(uuid: managedUUID, mode: .managed, model: "managed-first")
        installConfiguration(uuid: localUUID, mode: .localCLI, model: "local")
        installConfiguration(uuid: otherManagedUUID, mode: .managed, model: "managed-second")
        defer { [managedUUID, localUUID, otherManagedUUID].forEach(restoreConfiguration) }

        coordinator.observe(uuid: managedUUID)
        let managedToken = UUID(), localToken = UUID(), otherManagedToken = UUID()
        let managedCancel = AtomicCounter(), localCancel = AtomicCounter(), otherManagedCancel = AtomicCounter()
        try coordinator.register(
            token: managedToken,
            configuration: CodexServiceConfig(uuid: managedUUID),
            cancel: managedCancel.increment
        )
        try coordinator.register(
            token: localToken,
            configuration: CodexServiceConfig(uuid: localUUID),
            cancel: localCancel.increment
        )
        try coordinator.register(
            token: otherManagedToken,
            configuration: CodexServiceConfig(uuid: otherManagedUUID),
            cancel: otherManagedCancel.increment
        )

        Defaults[CodexServiceConfig.modelKey(uuid: managedUUID, mode: .managed)] = "managed-first-updated"
        await Task.yield()

        #expect(managedCancel.count == 1 && localCancel.isEmpty && otherManagedCancel.isEmpty)
        #expect(!coordinator.isCurrent(managedToken) && coordinator.isCurrent(localToken) && coordinator
            .isCurrent(otherManagedToken))
    }

    @Test(
        "account transitions cancel active managed work but retain local CLI work",
        arguments: CodexAccountOperation.allCases
    )
    func accountTransitionCancelsManagedOnly(operation: CodexAccountOperation) throws {
        let coordinator = CodexRequestCoordinator()
        let managedUUID = UUID().uuidString, localUUID = UUID().uuidString, otherManagedUUID = UUID().uuidString
        installConfiguration(uuid: managedUUID, mode: .managed, model: "managed-first")
        installConfiguration(uuid: localUUID, mode: .localCLI, model: "local")
        installConfiguration(uuid: otherManagedUUID, mode: .managed, model: "managed-second")
        defer {
            coordinator.setAccountOperation(nil)
            [managedUUID, localUUID, otherManagedUUID].forEach(restoreConfiguration)
        }

        let managedToken = UUID(), localToken = UUID(), otherManagedToken = UUID()
        let managedCancel = AtomicCounter(), localCancel = AtomicCounter(), otherManagedCancel = AtomicCounter()
        try coordinator.register(
            token: managedToken,
            configuration: CodexServiceConfig(uuid: managedUUID),
            cancel: managedCancel.increment
        )
        try coordinator.register(
            token: localToken,
            configuration: CodexServiceConfig(uuid: localUUID),
            cancel: localCancel.increment
        )
        try coordinator.register(
            token: otherManagedToken,
            configuration: CodexServiceConfig(uuid: otherManagedUUID),
            cancel: otherManagedCancel.increment
        )

        coordinator.setAccountOperation(operation)

        #expect(managedCancel.count == 1 && otherManagedCancel.count == 1 && localCancel.isEmpty)
        #expect(!coordinator.isCurrent(managedToken) && !coordinator.isCurrent(otherManagedToken) && coordinator
            .isCurrent(localToken))

        let blockedToken = UUID(), blockedCancel = AtomicCounter()
        let admission = try coordinator.register(
            token: blockedToken,
            configuration: CodexServiceConfig(uuid: managedUUID),
            cancel: blockedCancel.increment
        )
        #expect(admission == .blocked(operation) && coordinator.isCurrent(blockedToken) && blockedCancel.isEmpty)
    }

    @Test("removing one registration does not cancel another request")
    func removeLeavesOtherRegistrationsUntouched() throws {
        let coordinator = CodexRequestCoordinator()
        let uuid = UUID().uuidString
        installConfiguration(uuid: uuid, mode: .managed, model: "managed")
        defer { restoreConfiguration(uuid: uuid) }

        let removedToken = UUID(), retainedToken = UUID()
        let removedCancel = AtomicCounter(), retainedCancel = AtomicCounter()
        let configuration = CodexServiceConfig(uuid: uuid)
        try coordinator.register(token: removedToken, configuration: configuration, cancel: removedCancel.increment)
        try coordinator.register(token: retainedToken, configuration: configuration, cancel: retainedCancel.increment)

        coordinator.remove(removedToken)

        #expect(!coordinator.isCurrent(removedToken) && coordinator.isCurrent(retainedToken))
        #expect(removedCancel.isEmpty && retainedCancel.isEmpty)
    }

    @Test("reading stored selections preserves retired managed and custom local CLI values")
    func readingConfigurationDoesNotRewriteStoredSelections() {
        let uuid = UUID().uuidString
        let managedModel = "gpt-5.4-mini", localModel = "my-local-codex"
        installConfiguration(uuid: uuid, mode: .managed, model: managedModel)
        Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)] = .ultra
        Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)] = localModel
        Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)] = .max
        defer { restoreConfiguration(uuid: uuid) }

        let managed = CodexServiceConfig(uuid: uuid)
        #expect(managed.mode == .managed && managed.model == managedModel && managed.effort == .ultra)
        #expect(Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] == managedModel)
        #expect(Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)] == .ultra)

        Defaults[CodexAccessMode.key(uuid: uuid)] = .localCLI
        let local = CodexServiceConfig(uuid: uuid)
        #expect(local.mode == .localCLI && local.model == localModel && local.effort == .max)
        #expect(Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)] == localModel)
        #expect(Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)] == .max)
    }

    @Test("reasoning effort candidates follow mode and managed model catalog")
    func reasoningEffortCandidatesFollowModeAndManagedModelCatalog() {
        #expect(CodexServiceConfig.reasoningEfforts(mode: .localCLI, model: "gpt-6-astra") == [.default])
        #expect(CodexServiceConfig.reasoningEfforts(mode: .managed, model: "gpt-5.5") == [
            .default,
            .low,
            .medium,
            .high,
            .xhigh,
        ])
        if CodexRuntime.bundledModelNames.contains("gpt-5.6-luna") {
            let lunaEfforts = CodexServiceConfig.reasoningEfforts(mode: .managed, model: "gpt-5.6-luna")
            #expect(lunaEfforts == [.default, .low, .medium, .high, .xhigh, .max] && !lunaEfforts.contains(.ultra))
        }
    }
}

private func installConfiguration(uuid: String, mode: CodexAccessMode, model: String) {
    Defaults[CodexAccessMode.key(uuid: uuid)] = mode
    Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: mode)] = model
    Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: mode)] = .default
}

private func restoreConfiguration(uuid: String) {
    Defaults[CodexAccessMode.key(uuid: uuid)] = .managed
    Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] = CodexRuntime.defaultModel
    Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)] = .default
    Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)] = ""
    Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)] = .default
}
