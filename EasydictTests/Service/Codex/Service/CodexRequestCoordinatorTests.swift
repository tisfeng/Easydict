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

/// Verifies registrations are isolated by service ID and configuration changes.
@Suite("Codex request coordinator", .serialized)
struct CodexRequestCoordinatorTests {
    // MARK: Internal

    @Test("model and effort invalidation only cancels matching UUID")
    @MainActor
    func modelAndEffortInvalidationIsScopedToUUID() async throws {
        let coordinator = CodexRequestCoordinator()
        let firstUUID = UUID().uuidString
        let secondUUID = UUID().uuidString
        installConfiguration(uuid: firstUUID, model: "first-model")
        installConfiguration(uuid: secondUUID, model: "second-model")
        defer { [firstUUID, secondUUID].forEach(resetConfiguration) }

        coordinator.observe(uuid: firstUUID)
        let firstToken = UUID()
        let secondToken = UUID()
        let firstCancel = OSAllocatedUnfairLock(initialState: 0)
        let secondCancel = OSAllocatedUnfairLock(initialState: 0)
        try register(coordinator, token: firstToken, uuid: firstUUID, counter: firstCancel)
        try register(coordinator, token: secondToken, uuid: secondUUID, counter: secondCancel)

        Defaults[CodexServiceConfig.modelKey(uuid: firstUUID)] = "first-updated"
        try await waitUntil { firstCancel.withLock { $0 == 1 } }

        #expect(secondCancel.withLock { $0 == 0 })
        #expect(!coordinator.isCurrent(firstToken) && coordinator.isCurrent(secondToken))

        let nextToken = UUID()
        let nextCancel = OSAllocatedUnfairLock(initialState: 0)
        try register(coordinator, token: nextToken, uuid: firstUUID, counter: nextCancel)
        Defaults[CodexServiceConfig.effortKey(uuid: firstUUID)] = .high
        try await waitUntil { nextCancel.withLock { $0 == 1 } }
        #expect(secondCancel.withLock { $0 == 0 } && coordinator.isCurrent(secondToken))
    }

    @Test("invalidate and remove leave unrelated registrations intact")
    func invalidateAndRemoveScope() throws {
        let coordinator = CodexRequestCoordinator()
        let firstUUID = UUID().uuidString
        let secondUUID = UUID().uuidString
        installConfiguration(uuid: firstUUID, model: "first-model")
        installConfiguration(uuid: secondUUID, model: "second-model")
        defer { [firstUUID, secondUUID].forEach(resetConfiguration) }

        let removedToken = UUID()
        let firstToken = UUID()
        let secondToken = UUID()
        let removedCancel = OSAllocatedUnfairLock(initialState: 0)
        let firstCancel = OSAllocatedUnfairLock(initialState: 0)
        let secondCancel = OSAllocatedUnfairLock(initialState: 0)
        try register(coordinator, token: removedToken, uuid: firstUUID, counter: removedCancel)
        try register(coordinator, token: firstToken, uuid: firstUUID, counter: firstCancel)
        try register(coordinator, token: secondToken, uuid: secondUUID, counter: secondCancel)

        coordinator.remove(removedToken)
        #expect(!coordinator.isCurrent(removedToken) && removedCancel.withLock { $0 == 0 })

        coordinator.invalidate(uuid: firstUUID)
        #expect(firstCancel.withLock { $0 == 1 } && secondCancel.withLock { $0 == 0 })
        #expect(!coordinator.isCurrent(firstToken) && coordinator.isCurrent(secondToken))
    }

    // MARK: Private

    private func register(
        _ coordinator: CodexRequestCoordinator,
        token: UUID,
        uuid: String,
        counter: OSAllocatedUnfairLock<Int>
    ) throws {
        try coordinator.register(
            token: token,
            configuration: CodexServiceConfig(uuid: uuid),
            cancel: { counter.withLock { $0 += 1 } }
        )
    }
}

private func installConfiguration(uuid: String, model: String) {
    Defaults[CodexServiceConfig.modelKey(uuid: uuid)] = model
    Defaults[CodexServiceConfig.effortKey(uuid: uuid)] = .default
}

private func resetConfiguration(uuid: String) {
    Defaults.reset(
        CodexServiceConfig.modelKey(uuid: uuid),
        CodexServiceConfig.effortKey(uuid: uuid)
    )
}
