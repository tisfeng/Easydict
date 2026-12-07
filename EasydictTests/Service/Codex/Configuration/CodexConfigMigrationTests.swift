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
    @Test("discovers legacy Codex UUIDs only from persisted Codex evidence")
    func legacySnapshotDiscovery() {
        #expect(CodexConfigMigration.legacyUUIDs(in: [:]).isEmpty)
        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kAllServiceTypesKey-window-a": ["OpenAI", "DeepSeek"],
            "EZOpenAIModel_orphaned_Key": "",
            "kQueryServiceRecordKey": queryRecord(service: "OpenAI", count: 1),
        ]).isEmpty)

        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kAllServiceTypesKey-window-a": ["CodexCLI", "CodexCLI#first"],
            "kAllServiceTypesKey-window-b": ["CodexCLI#second"],
        ]) == Set(["", "first", "second"]))

        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kServiceInfoStorageKey-CodexCLI-disabled-instance-serviceUsageStatus": Data(),
        ]) == Set(["disabled-instance"]))

        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "EZCodexCLIModel_removed-instance_Key": "",
            "EZCodexCLIReasoningEffort_removed-instance_Key": "",
        ]) == Set(["removed-instance"]))

        let retiredModelKey = "EZCodexCLIModel_retired_Key"
        let retiredEffortKey = "EZCodexCLIReasoningEffort_retired_Key"
        let retiredSnapshot: [String: Any] = [retiredModelKey: "gpt-5.4-mini", retiredEffortKey: "ultra"]
        #expect(CodexConfigMigration.legacyUUIDs(in: retiredSnapshot) == Set(["retired"]))
        #expect(retiredSnapshot[retiredModelKey] as? String == "gpt-5.4-mini")
        #expect(retiredSnapshot[retiredEffortKey] as? String == "ultra")
    }

    @Test("excludes instances with explicit current or future access modes")
    func excludesInstancesWithExistingMode() {
        let snapshot: [String: Any] = [
            "kAllServiceTypesKey-window": ["CodexCLI#managed", "CodexCLI#local", "CodexCLI#future"],
            CodexAccessMode.key(uuid: "managed").name: CodexAccessMode.managed.rawValue,
            CodexAccessMode.key(uuid: "local").name: CodexAccessMode.localCLI.rawValue,
            CodexAccessMode.key(uuid: "future").name: "a-future-mode",
        ]
        #expect(CodexConfigMigration.legacyUUIDs(in: snapshot).isEmpty)
    }

    @Test("requires positive query count and becomes idempotent after mode write")
    func queryCountAndIdempotency() {
        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kQueryServiceRecordKey": queryRecord(service: "CodexCLI", count: 0),
        ]).isEmpty)
        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kQueryServiceRecordKey": queryRecord(service: "CodexCLI", count: -1),
        ]).isEmpty)
        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kQueryServiceRecordKey": queryRecord(service: "CodexCLI", count: 1),
        ]) == Set([""]))

        let uuid = "legacy-instance"
        var snapshot: [String: Any] = ["kAllServiceTypesKey-window": ["CodexCLI#\(uuid)"]]
        #expect(CodexConfigMigration.legacyUUIDs(in: snapshot) == Set([uuid]))
        snapshot[CodexAccessMode.key(uuid: uuid).name] = CodexAccessMode.localCLI.rawValue
        #expect(CodexConfigMigration.legacyUUIDs(in: snapshot).isEmpty)
    }

    @Test("detects retired minimal effort across local, managed, default, and custom keys")
    func detectsMinimalEffortKeysAcrossModesAndInstances() {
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
        let managedKeyName = "EZCodexCLICodexManagedReasoningEffort_\(uuid)_Key"
        let modeKey = CodexAccessMode.key(uuid: uuid)
        UserDefaults.standard.set("minimal", forKey: localKeyName)
        UserDefaults.standard.set("minimal", forKey: managedKeyName)
        defer {
            UserDefaults.standard.removeObject(forKey: modeKey.name)
            UserDefaults.standard.removeObject(forKey: localKeyName)
            UserDefaults.standard.removeObject(forKey: managedKeyName)
        }

        // Read-only configuration snapshot resolves unmigrated minimal to low without mutating storage.
        let managedSnapshot = CodexServiceConfig(uuid: uuid)
        #expect(managedSnapshot.effort == .low)
        #expect(UserDefaults.standard.string(forKey: managedKeyName) == "minimal")

        Defaults[modeKey] = .localCLI
        let localSnapshot = CodexServiceConfig(uuid: uuid)
        #expect(localSnapshot.effort == .low)
        #expect(UserDefaults.standard.string(forKey: localKeyName) == "minimal")

        let localKey = CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)
        let managedKey = CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)

        #expect(Defaults[localKey] == .low)
        #expect(Defaults[managedKey] == .low)
        #expect(UserDefaults.standard.string(forKey: localKeyName) == "low")
        #expect(UserDefaults.standard.string(forKey: managedKeyName) == "low")
    }
}

private func queryRecord(service: String, count: Int) -> [String: [String: Any]] {
    [service: ["queryCount": NSNumber(value: count)]]
}
