//
//  CodexCLIServiceConfigurationView.swift
//  Easydict
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

// MARK: - CodexCLIServiceConfigurationView

/// Configuration view for the Codex CLI translation service.
///
/// Hides API key, endpoint, model and think-tag sections
/// since they are not applicable to CLI tools.
struct CodexCLIServiceConfigurationView: View {
    // MARK: Lifecycle

    init(service: CodexService) {
        self.service = service
        self._localEffort = .init(service.reasoningEffortKey)
        self._localModel = .init(service.modelKey)
        self._needsManagedMigration = State(
            initialValue: CodexServiceConfig.hasRetiredManagedMode(uuid: service.uuid)
        )
        CodexRequestCoordinator.shared.observe(uuid: service.uuid)
    }

    // MARK: Internal

    var body: some View {
        Section {
            CLIInstallationStatusRow(
                titleKey: "service.codex_cli.name",
                riskWarningKey: "service.codex_cli.risk_warning",
                notInstalledKey: "service.codex_cli.not_installed",
                detectPath: { CodexCLIInstallation.detectBinaryPath() }
            )
            if needsManagedMigration {
                VStack(alignment: .leading, spacing: 8) {
                    Text("service.codex_cli.managed_retired.notice")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("service.codex_cli.managed_retired.switch_button") {
                        CodexServiceConfig.clearRetiredManagedMode(uuid: service.uuid)
                        CodexRequestCoordinator.shared.invalidate(uuid: service.uuid)
                        needsManagedMigration = false
                    }
                }
            }
            if !localEfforts.contains(localEffort) {
                Text("service.codex_cli.local.unsupported_effort")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }

        // Empty model / `.default` effort defers to ~/.codex/config.toml.
        Section("service.codex_cli.advanced") {
            InputCell(
                textFieldTitleKey: "service.configuration.codex_cli.model.title",
                key: service.modelKey,
                placeholder: "service.configuration.codex_cli.model.placeholder"
            )
            Picker("service.configuration.codex_cli.reasoning_effort.title", selection: localEffortSelection) {
                if localEffortSelection.wrappedValue == nil {
                    Text("service.codex_cli.managed.select_effort")
                        .tag(nil as CodexReasoningEffort?)
                        .disabled(true)
                }
                ForEach(localEfforts, id: \.self) { effort in
                    Text(effort.title).tag(Optional(effort))
                }
            }
        }
        StreamConfigurationView(
            service: service,
            showAPIKeySection: false,
            showEndpointSection: false,
            showSupportedModelsSection: false,
            showUsedModelSection: false,
            showThinkTagContent: false,
            validationDisabled: needsManagedMigration
        )
        .task(id: localModel) {
            let requestedModel = localModel
            do {
                let discovered = try await CodexAppServer.shared.availableLocalModels()
                try Task.checkCancellation()
                guard localModel == requestedModel else { return }
                localModels = discovered
                localEffort = CodexServiceConfig.compatibleLocalEffort(
                    localEffort, model: localModel, models: discovered
                )
            } catch {
                guard !Task.isCancelled, localModel == requestedModel else { return }
                // A failed scan must not advertise preset capabilities or change saved choices.
                localModels = []
            }
        }
    }

    // MARK: Private

    @State private var localModels: [CodexAppServer.LocalModel] = []
    @State private var needsManagedMigration: Bool

    private let service: CodexService
    @Default private var localEffort: CodexReasoningEffort
    @Default private var localModel: String

    private var localEfforts: [CodexReasoningEffort] {
        CodexServiceConfig.reasoningEfforts(model: localModel, localModels: localModels)
    }

    private var localEffortSelection: Binding<CodexReasoningEffort?> {
        Binding(get: { localEfforts.contains(localEffort) ? localEffort : nil }, set: { effort in
            if let effort { localEffort = effort }
        })
    }
}
