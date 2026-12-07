//
//  CodexConfigMigrationTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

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
}

private func queryRecord(service: String, count: Int) -> [String: [String: Any]] {
    [service: ["queryCount": NSNumber(value: count)]]
}
