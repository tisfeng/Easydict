//
//  CodexServiceConfig.swift
//  Easydict
//
//  Created by Alfred on 2026/09/07.
//

import Combine
import Defaults
import Foundation

// MARK: - CodexServiceConfig

/// Captures local Codex CLI model and reasoning-effort settings for one service instance.
struct CodexServiceConfig: Equatable {
    // MARK: Lifecycle

    init(uuid: String) {
        self.uuid = uuid
        self.model = Defaults[Self.modelKey(uuid: uuid)]
        // Avoid writing UserDefaults while CodexRequestCoordinator holds its NSLock,
        // since Defaults observers call back into invalidate() on the same lock.
        let effortKey = Self.effortKey(uuid: uuid, migrate: false)
        if UserDefaults.standard.object(forKey: effortKey.name) as? String
            == CodexConfigMigration.retiredMinimalEffortRawValue {
            self.effort = .low
        } else {
            self.effort = Defaults[effortKey]
        }
    }

    // MARK: Internal

    let uuid: String
    let model: String
    let effort: CodexReasoningEffort

    static func hasRetiredManagedMode(uuid: String, in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.string(forKey: CodexConfigMigration.accessModeKeyName(uuid: uuid))
            == CodexConfigMigration.retiredManagedModeRawValue
    }

    static func clearRetiredManagedMode(uuid: String, in userDefaults: UserDefaults = .standard) {
        userDefaults.removeObject(forKey: CodexConfigMigration.accessModeKeyName(uuid: uuid))
    }

    static func reasoningEfforts(
        model: String,
        localModels: [CodexAppServer.LocalModel] = []
    )
        -> [CodexReasoningEffort] {
        [.default] + (localModel(model, in: localModels)?.efforts.filter { $0 != .default } ?? [])
    }

    static func localModel(_ model: String, in models: [CodexAppServer.LocalModel])
        -> CodexAppServer.LocalModel? {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return models.first { model.isEmpty ? $0.isDefault : $0.identifier == model }
    }

    /// Repairs only selections disproven by a successfully discovered model.
    static func compatibleLocalEffort(
        _ effort: CodexReasoningEffort, model: String, models: [CodexAppServer.LocalModel]
    )
        -> CodexReasoningEffort {
        guard let selected = localModel(model, in: models), effort != .default,
              !selected.efforts.contains(effort) else { return effort }
        return .default
    }

    static func modelKey(uuid: String) -> Defaults.Key<String> {
        serivceConfigurationKey(.model, serviceType: .codexCLI, id: uuid, defaultValue: "")
    }

    static func effortKey(uuid: String, migrate: Bool = true) -> Defaults.Key<CodexReasoningEffort> {
        let key: Defaults.Key<CodexReasoningEffort> = serivceConfigurationKey(
            .reasoningEffort,
            serviceType: .codexCLI,
            id: uuid,
            defaultValue: .default
        )
        if migrate {
            CodexConfigMigration.migrateMinimalEffortIfNeeded(forKey: key.name)
        }
        return key
    }
}
