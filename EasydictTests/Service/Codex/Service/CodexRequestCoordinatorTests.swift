//
//  CodexRequestCoordinatorTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
@testable import Easydict
import Foundation
import os
import Testing

// MARK: - CodexRequestCoordinatorTests

/// Verifies registrations are isolated by service ID, mode, and account activity.
@Suite("Codex request coordinator", .serialized)
struct CodexRequestCoordinatorTests {
    // MARK: Internal

    @Test("model invalidation only cancels matching UUID and active access mode")
    @MainActor
    func modelInvalidationIsScopedToUUIDAndMode() async throws {
        let coordinator = CodexRequestCoordinator()
        let managedUUID = UUID().uuidString, localUUID = UUID().uuidString, otherManagedUUID = UUID().uuidString
        installConfiguration(uuid: managedUUID, mode: .managed, model: "managed-first")
        installConfiguration(uuid: localUUID, mode: .localCLI, model: "local")
        installConfiguration(uuid: otherManagedUUID, mode: .managed, model: "managed-second")
        defer { [managedUUID, localUUID, otherManagedUUID].forEach(resetConfiguration) }

        coordinator.observe(uuid: managedUUID)
        let managedToken = UUID(), localToken = UUID(), otherManagedToken = UUID()
        let managedCancel = OSAllocatedUnfairLock(initialState: 0)
        let localCancel = OSAllocatedUnfairLock(initialState: 0)
        let otherCancel = OSAllocatedUnfairLock(initialState: 0)
        try register(coordinator, token: managedToken, uuid: managedUUID, counter: managedCancel)
        try register(coordinator, token: localToken, uuid: localUUID, counter: localCancel)
        try register(coordinator, token: otherManagedToken, uuid: otherManagedUUID, counter: otherCancel)

        // Editing the inactive mode on the same UUID must not cancel the active managed request.
        Defaults[CodexServiceConfig.modelKey(uuid: managedUUID, mode: .localCLI)] = "inactive-local-edit"
        await MainActor.run {}
        #expect(managedCancel.withLock { $0 == 0 } && coordinator.isCurrent(managedToken))

        Defaults[CodexServiceConfig.modelKey(uuid: managedUUID, mode: .managed)] = "managed-first-updated"
        try await waitUntil { managedCancel.withLock { $0 == 1 } }

        #expect(localCancel.withLock { $0 == 0 } && otherCancel.withLock { $0 == 0 })
        #expect(!coordinator.isCurrent(managedToken) && coordinator.isCurrent(localToken) && coordinator
            .isCurrent(otherManagedToken))
    }

    @Test(
        "account transitions cancel managed requests only and remove leaves siblings untouched",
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
            [managedUUID, localUUID, otherManagedUUID].forEach(resetConfiguration)
        }

        let managedToken = UUID(), localToken = UUID(), keptToken = UUID()
        let managedCancel = OSAllocatedUnfairLock(initialState: 0)
        let localCancel = OSAllocatedUnfairLock(initialState: 0)
        let keptCancel = OSAllocatedUnfairLock(initialState: 0)
        try register(coordinator, token: managedToken, uuid: managedUUID, counter: managedCancel)
        try register(coordinator, token: localToken, uuid: localUUID, counter: localCancel)
        try register(coordinator, token: keptToken, uuid: otherManagedUUID, counter: keptCancel)

        coordinator.remove(managedToken)
        #expect(!coordinator.isCurrent(managedToken) && managedCancel.withLock { $0 == 0 } && coordinator
            .isCurrent(keptToken))

        coordinator.setAccountOperation(operation)
        #expect(keptCancel.withLock { $0 == 1 } && localCancel.withLock { $0 == 0 })
        #expect(!coordinator.isCurrent(keptToken) && coordinator.isCurrent(localToken))

        let blockedToken = UUID(), blockedCancel = OSAllocatedUnfairLock(initialState: 0)
        let admission = try register(coordinator, token: blockedToken, uuid: managedUUID, counter: blockedCancel)
        #expect(admission == .blocked(operation) && coordinator.isCurrent(blockedToken) && blockedCancel
            .withLock { $0 == 0 })
    }

    // MARK: Private

    @discardableResult
    private func register(
        _ coordinator: CodexRequestCoordinator,
        token: UUID,
        uuid: String,
        counter: OSAllocatedUnfairLock<Int>
    ) throws
        -> CodexRequestCoordinator.Admission {
        try coordinator.register(
            token: token,
            configuration: CodexServiceConfig(uuid: uuid),
            cancel: { counter.withLock { $0 += 1 } }
        )
    }
}

private func installConfiguration(uuid: String, mode: CodexAccessMode, model: String) {
    Defaults[CodexAccessMode.key(uuid: uuid)] = mode
    Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: mode)] = model
    Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: mode)] = .default
}

private func resetConfiguration(uuid: String) {
    Defaults.reset(
        CodexAccessMode.key(uuid: uuid),
        CodexServiceConfig.modelKey(uuid: uuid, mode: .managed),
        CodexServiceConfig.effortKey(uuid: uuid, mode: .managed),
        CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI),
        CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)
    )
}
