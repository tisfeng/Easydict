//
//  CodexConfigMigration.swift
//  Easydict
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
import Foundation

/// Detects retired Codex settings from raw persistent storage without constructing services.
enum CodexConfigMigration {
    // MARK: Internal

    static let retiredMinimalEffortRawValue = "minimal"
    static let retiredManagedModeRawValue = "managed"

    static func accessModeKeyName(uuid: String) -> String {
        let key: Defaults.Key<String> = serivceConfigurationKey(
            .codexAccessMode, serviceType: .codexCLI, id: uuid, defaultValue: ""
        )
        return key.name
    }

    static func minimalEffortKeys(in snapshot: [String: Any]) -> [String] {
        snapshot.compactMap { key, value in
            guard value as? String == retiredMinimalEffortRawValue,
                  isEffortStorageKey(key) else { return nil }
            return key
        }.sorted()
    }

    static func migrateMinimalEffortIfNeeded(
        forKey key: String,
        in userDefaults: UserDefaults = .standard
    ) {
        guard userDefaults.object(forKey: key) as? String == retiredMinimalEffortRawValue else { return }
        userDefaults.set(CodexReasoningEffort.low.rawValue, forKey: key)
    }

    // MARK: Private

    private static let effortConfigurations: [ServiceConfigurationKey] = [
        .reasoningEffort, .codexManagedReasoningEffort,
    ]

    private static func isEffortStorageKey(_ key: String) -> Bool {
        effortConfigurations.contains { configuration in
            let prefix = "EZCodexCLI" + configuration.rawValue.capitalizeFirstLetter()
            return key == prefix + "Key" || (key.hasPrefix(prefix + "_") && key.hasSuffix("_Key"))
        }
    }
}
