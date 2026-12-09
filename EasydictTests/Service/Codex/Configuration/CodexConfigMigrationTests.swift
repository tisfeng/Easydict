//
//  CodexConfigMigrationTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - CodexConfigMigrationTests

@Suite("Codex config migration")
struct CodexConfigMigrationTests {
    @Test("detects retired minimal effort across default and custom keys")
    func detectsMinimalEffortKeysAcrossInstances() {
        let customUUID = "custom-\(UUID().uuidString)"
        let snapshot: [String: Any] = [
            "EZCodexCLIReasoningEffortKey": "minimal",
            "EZCodexCLIReasoningEffort_\(customUUID)_Key": "minimal",
            "EZCodexCLICodexManagedReasoningEffortKey": "minimal",
            "EZCodexCLICodexManagedReasoningEffort_\(customUUID)_Key": "high",
            "EZOpenAIReasoningEffortKey": "minimal",
        ]

        #expect(CodexConfigMigration.minimalEffortKeys(in: snapshot) == [
            "EZCodexCLICodexManagedReasoningEffortKey",
            "EZCodexCLIReasoningEffortKey",
            "EZCodexCLIReasoningEffort_\(customUUID)_Key",
        ])
    }

    @Test("effortKey migrates persisted minimal to low before typed read")
    func effortKeyMigratesPersistedMinimalToLowBeforeTypedRead() {
        let uuid = "minimal-migration-\(UUID().uuidString)"
        let localKeyName = "EZCodexCLIReasoningEffort_\(uuid)_Key"
        UserDefaults.standard.set("minimal", forKey: localKeyName)
        defer {
            UserDefaults.standard.removeObject(forKey: localKeyName)
        }

        // Read-only configuration snapshot resolves unmigrated minimal to low without mutating storage.
        let snapshot = CodexServiceConfig(uuid: uuid)
        #expect(snapshot.effort == .low)
        #expect(UserDefaults.standard.string(forKey: localKeyName) == "minimal")

        let key = CodexServiceConfig.effortKey(uuid: uuid)
        #expect(Defaults[key] == .low)
        #expect(UserDefaults.standard.string(forKey: localKeyName) == "low")
    }

    @Test("detects and clears retired managed mode flag without affecting local settings")
    func detectsAndClearsRetiredManagedMode() {
        let uuid = "retired-managed-\(UUID().uuidString)"
        let modeKeyName = CodexConfigMigration.accessModeKeyName(uuid: uuid)
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid)
        Defaults[localModelKey] = "custom-local-model"
        defer {
            UserDefaults.standard.removeObject(forKey: modeKeyName)
            Defaults.reset(localModelKey)
        }

        #expect(!CodexServiceConfig.hasRetiredManagedMode(uuid: uuid))

        UserDefaults.standard.set("localCLI", forKey: modeKeyName)
        #expect(!CodexServiceConfig.hasRetiredManagedMode(uuid: uuid))

        UserDefaults.standard.set("managed", forKey: modeKeyName)
        #expect(CodexServiceConfig.hasRetiredManagedMode(uuid: uuid))

        CodexServiceConfig.clearRetiredManagedMode(uuid: uuid)
        #expect(!CodexServiceConfig.hasRetiredManagedMode(uuid: uuid))
        #expect(Defaults[localModelKey] == "custom-local-model")
    }
}
