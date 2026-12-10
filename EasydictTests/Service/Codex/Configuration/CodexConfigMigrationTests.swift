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
    @Test("discovers legacy Codex UUIDs from persisted Codex evidence only")
    func legacySnapshotDiscovery() {
        let snapshot: [String: Any] = [
            "kAllServiceTypesKey-window-a": ["OpenAI", "CodexCLI", "CodexCLI#first"],
            "kAllServiceTypesKey-window-b": ["CodexCLI#second"],
            "EZOpenAIModel_orphaned_Key": "",
            "kServiceInfoStorageKey-CodexCLI-disabled-instance-serviceUsageStatus": Data(),
            "EZCodexCLIModel_removed-instance_Key": "",
            "EZCodexCLIReasoningEffort_retired_Key": "ultra",
            "kQueryServiceRecordKey": ["OpenAI": ["queryCount": NSNumber(value: 1)]],
        ]
        #expect(CodexConfigMigration.legacyUUIDs(in: snapshot) == Set([
            "",
            "first",
            "second",
            "disabled-instance",
            "removed-instance",
            "retired",
        ]))
    }

    @Test("excludes instances with explicit current or future access modes and becomes idempotent")
    func excludesExistingModesAndIdempotency() {
        var snapshot: [String: Any] = [
            "kAllServiceTypesKey-window": ["CodexCLI#managed", "CodexCLI#local", "CodexCLI#future", "CodexCLI#legacy"],
            CodexAccessMode.key(uuid: "managed").name: CodexAccessMode.managed.rawValue,
            CodexAccessMode.key(uuid: "local").name: CodexAccessMode.localCLI.rawValue,
            CodexAccessMode.key(uuid: "future").name: "a-future-mode",
        ]
        #expect(CodexConfigMigration.legacyUUIDs(in: snapshot) == Set(["legacy"]))
        snapshot[CodexAccessMode.key(uuid: "legacy").name] = CodexAccessMode.localCLI.rawValue
        #expect(CodexConfigMigration.legacyUUIDs(in: snapshot).isEmpty)
    }

    @Test("requires positive query count for query-record fallback")
    func queryRecordCountThreshold() {
        for count in [-1, 0] {
            #expect(CodexConfigMigration.legacyUUIDs(in: [
                "kQueryServiceRecordKey": ["CodexCLI": ["queryCount": NSNumber(value: count)]],
            ]).isEmpty)
        }
        #expect(CodexConfigMigration.legacyUUIDs(in: [
            "kQueryServiceRecordKey": ["CodexCLI": ["queryCount": NSNumber(value: 1)]],
        ]) == Set([""]))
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
