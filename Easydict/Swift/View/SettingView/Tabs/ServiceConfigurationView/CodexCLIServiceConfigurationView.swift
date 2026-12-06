//
//  CodexCLIServiceConfigurationView.swift
//  Easydict
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SFSafeSymbols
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
        self._accessMode = .init(service.accessModeKey)
        self._managedModel = .init(service.managedModelKey)
        self._managedEffort = .init(service.managedReasoningEffortKey)
        self._localEffort = .init(service.reasoningEffortKey)
        self._localModel = .init(service.modelKey)
        CodexRequestCoordinator.shared.observe(uuid: service.uuid)
    }

    // MARK: Internal

    var body: some View {
        Section {
            if accessMode == .managed {
                CodexManagedAccountView(configuration: CodexServiceConfig(uuid: service.uuid))
                if !isManagedModelSupported || !managedEfforts.contains(managedEffort) {
                    Text("service.codex_cli.managed.unsupported_selection")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } else {
                CodexCLIStatusRow()
                if hasKnownLocalCapabilities {
                    if !localEfforts.contains(localEffort) {
                        if case let .override(fallback) = localEffortResolution {
                            Text("service.codex_cli.local.unsupported_effort_fallback \(effortDisplayTitle(fallback))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Text("service.codex_cli.local.unsupported_effort")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else if localEffort == .default {
                        switch localEffortResolution {
                        case let .override(fallback):
                            Text("service.codex_cli.local.inherited_effort_fallback \(effortDisplayTitle(fallback))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        case .unsupported:
                            Text("service.codex_cli.local.inherited_effort_unsupported")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        case .passThroughExplicit, .useInherited:
                            EmptyView()
                        }
                    }
                }
            }
        }

        // Managed `.default` effort uses the selected model's catalog default.
        // Local CLI empty/default values defer to ~/.codex/config.toml instead.
        Section("service.codex_cli.advanced") {
            StaticPickerCell(
                titleKey: "service.codex_cli.mode.title",
                key: service.accessModeKey,
                values: CodexAccessMode.allCases
            )
            if accessMode == .managed {
                Picker("service.configuration.codex_cli.model.title", selection: managedModelSelection) {
                    ForEach(CodexRuntime.bundledModelNames, id: \.self) { model in
                        Text(verbatim: model).tag(Optional(model))
                    }
                }
                Picker(
                    "service.configuration.codex_cli.reasoning_effort.title",
                    selection: managedEffortSelection
                ) {
                    if managedEffortSelection.wrappedValue == nil {
                        Text("service.codex_cli.managed.select_effort")
                            .tag(nil as CodexReasoningEffort?)
                            .disabled(true)
                    }
                    ForEach(managedEfforts, id: \.self) { effort in
                        Text(effort == .default ? "service.codex_cli.managed.reasoning_default" : effort.title)
                            .tag(Optional(effort))
                    }
                }
                .disabled(!isManagedModelSupported)
            } else {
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
                    ForEach(pickerLocalEfforts, id: \.self) { effort in
                        Text(effort.title).tag(Optional(effort))
                    }
                }
            }
        }
        #if AGENT_CLI_DEBUG
        if accessMode == .localCLI {
            Section {
                Button("service.codex_cli.debug_log.show_window") {
                    CodexCLIDebugWindowController.shared.toggle()
                }
            }
        }
        #endif
        StreamConfigurationView(
            service: service,
            showAPIKeySection: false,
            showEndpointSection: false,
            showSupportedModelsSection: false,
            showUsedModelSection: false,
            showThinkTagContent: false,
            validationAction: accessMode == .managed ? validateManagedConnection : nil,
            validationDisabled: accessMode == .managed && !canValidateManagedConnection
        )
        .task(id: "\(accessMode.rawValue):\(localModel)") {
            guard accessMode == .localCLI else { return }
            let requestedModel = localModel
            do {
                let context = try await CodexAppServer.localCLI.localModelContext()
                try Task.checkCancellation()
                guard accessMode == .localCLI, localModel == requestedModel else { return }
                localModels = context.models
                localConfig = context.config
                localCatalogTrusted = context.catalogTrusted
            } catch {
                guard !Task.isCancelled, accessMode == .localCLI, localModel == requestedModel else { return }
                // A failed scan must not advertise preset capabilities or change saved choices.
                localModels = []
                localConfig = nil
                localCatalogTrusted = false
            }
        }
    }

    // MARK: Private

    @ObservedObject private var account = CodexAccount.shared
    @ObservedObject private var component = CodexComponentManager.shared
    @State private var localModels: [CodexAppServer.LocalModel] = []
    @State private var localConfig: CodexLocalConfigSummary?
    @State private var localCatalogTrusted = false

    private let service: CodexService
    @Default private var accessMode: CodexAccessMode
    @Default private var managedModel: String
    @Default private var managedEffort: CodexReasoningEffort
    @Default private var localEffort: CodexReasoningEffort
    @Default private var localModel: String

    private var canValidateManagedConnection: Bool {
        component.isReady && !component.isBusy && account.isSignedIn && !account.isBusy
    }

    private var isManagedModelSupported: Bool {
        CodexRuntime.bundledModelNames.contains(managedModel)
    }

    private var managedModelSelection: Binding<String?> {
        Binding(get: { isManagedModelSupported ? managedModel : nil }, set: { model in
            if let model { managedModel = model }
        })
    }

    private var managedEffortSelection: Binding<CodexReasoningEffort?> {
        Binding(get: { managedEfforts.contains(managedEffort) ? managedEffort : nil }, set: { effort in
            if let effort { managedEffort = effort }
        })
    }

    private var selectedLocalModel: CodexAppServer.LocalModel? {
        CodexServiceConfig.localModel(
            localModel,
            configuredModel: localConfig?.model,
            in: localModels
        )
    }

    private var localEfforts: [CodexReasoningEffort] {
        CodexServiceConfig.reasoningEfforts(
            mode: .localCLI,
            model: localModel,
            localModels: localCatalogTrusted ? localModels : [],
            configuredModel: localConfig?.model
        )
    }

    private var localEffortResolution: CodexLocalEffortResolution {
        CodexServiceConfig.resolveLocalEffort(
            explicitEffort: localEffort.cliValue,
            inheritedEffort: localConfig?.reasoningEffort,
            model: selectedLocalModel,
            catalogTrusted: localCatalogTrusted
        )
    }

    private var hasKnownLocalCapabilities: Bool {
        localCatalogTrusted && selectedLocalModel?.supportedEfforts.isEmpty == false
    }

    private var pickerLocalEfforts: [CodexReasoningEffort] {
        if hasKnownLocalCapabilities {
            return localEfforts
        }
        return localEffort == .default ? localEfforts : localEfforts + [localEffort]
    }

    private var localEffortSelection: Binding<CodexReasoningEffort?> {
        Binding(get: { pickerLocalEfforts.contains(localEffort) ? localEffort : nil }, set: { effort in
            if let effort { localEffort = effort }
        })
    }

    private var managedEfforts: [CodexReasoningEffort] {
        CodexServiceConfig.reasoningEfforts(mode: .managed, model: managedModel)
    }

    private func effortDisplayTitle(_ rawValue: String) -> String {
        switch CodexReasoningEffort(rawValue: rawValue) {
        case .default:
            String(localized: "service.codex_cli.reasoning_effort.default")
        case .minimal:
            String(localized: "service.codex_cli.reasoning_effort.minimal")
        case .low:
            String(localized: "service.codex_cli.reasoning_effort.low")
        case .medium:
            String(localized: "service.codex_cli.reasoning_effort.medium")
        case .high:
            String(localized: "service.codex_cli.reasoning_effort.high")
        case .xhigh:
            String(localized: "service.codex_cli.reasoning_effort.xhigh")
        case .max:
            String(localized: "service.codex_cli.reasoning_effort.max")
        case .ultra:
            String(localized: "service.codex_cli.reasoning_effort.ultra")
        case nil:
            rawValue
        }
    }

    private func validateManagedConnection() {
        let configuration = CodexServiceConfig(uuid: service.uuid)
        guard configuration.mode == .managed, canValidateManagedConnection else { return }
        account.validate(configuration: configuration)
    }
}

// MARK: - CodexCLIStatusRow

/// A row that shows whether the `codex` binary is detectable on this machine.
private struct CodexCLIStatusRow: View {
    // MARK: Internal

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("service.codex_cli.name")
                    .font(.body)
                if let path = detectedPath {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("service.codex_cli.risk_warning")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text("service.codex_cli.not_installed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if detectedPath != nil {
                Image(systemSymbol: .checkmarkCircleFill)
                    .foregroundStyle(.green)
            } else {
                Image(systemSymbol: .xmarkCircleFill)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { detect() }
    }

    // MARK: Private

    @State private var detectedPath: String?

    private func detect() {
        Task.detached(priority: .utility) {
            let path = CodexCLIInstallation.detectBinaryPath()
            await MainActor.run { detectedPath = path }
        }
    }
}
