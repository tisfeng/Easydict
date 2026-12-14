//
//  CLIServiceConfigurationView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - CLIServiceConfigurationView

/// Unified configuration view shared by all local LLM CLI translation services.
struct CLIServiceConfigurationView: View {
    // MARK: Lifecycle

    init(service: CLIService) {
        self.service = service
    }

    // MARK: Internal

    var body: some View {
        let serviceID = service.serviceTypeWithUniqueIdentifier()

        Section {
            CLIInstallationStatusRow(
                title: service.name(),
                notInstalledKey: LocalizedStringKey(service.cliNotInstalledKey),
                detectPath: { [service] in service.detectCLIBinaryPath() }
            )
            .id(serviceID)
        }

        Section {
            CLIModelConfigurationRows(
                service: service,
                catalogStore: service.cliCatalogStore
            )
            .id(serviceID)
            if service is CodexService {
                Picker("service.codex_cli.idle.title", selection: $lifetime) {
                    Text("service.codex_cli.idle.hour").tag(CodexIdleLifetime.oneHour)
                    Text("service.codex_cli.idle.six_hours").tag(CodexIdleLifetime.sixHours)
                    Text("service.codex_cli.idle.forever").tag(CodexIdleLifetime.forever)
                }
                .onChange(of: lifetime) { _ in CodexService.updateRuntime() }

                Text("service.codex_cli.idle.help")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        StreamConfigurationView(
            service: service,
            showAPIKeySection: false,
            showEndpointSection: false,
            showSupportedModelsSection: false,
            showUsedModelSection: false,
            showThinkTagContent: false
        )
    }

    // MARK: Private

    @Default(.codexIdleLifetime) private var lifetime
    private let service: CLIService
}

// MARK: - CLIInstallationStatusRow

private struct CLIInstallationStatusRow: View {
    // MARK: Internal

    let title: String
    let notInstalledKey: LocalizedStringKey
    let detectPath: @Sendable () -> String?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.body)
                if let path = detectedPath {
                    Text(verbatim: path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else {
                    Text(notInstalledKey)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Image(systemSymbol: detectedPath != nil ? .checkmarkCircleFill : .xmarkCircleFill)
                .foregroundStyle(detectedPath != nil ? .green : .red)
        }
        .task {
            let detect = detectPath
            detectedPath = await Task.detached(priority: .utility) { detect() }.value
        }
    }

    // MARK: Private

    @State private var detectedPath: String?
}

// MARK: - CLIModelConfigurationRows

private struct CLIModelConfigurationRows: View {
    // MARK: Lifecycle

    init(service: CLIService, catalogStore: CLIModelCatalogStore) {
        self.service = service
        self.catalogStore = catalogStore
        self._model = .init(service.modelKey)
        self._speed = .init(service.cliSpeedDefaultsKey)
        self._effort = .init(service.cliEffortDefaultsKey)
    }

    // MARK: Internal

    var body: some View {
        LabeledContent("service.cli.model.title") {
            HStack(spacing: 8) {
                Picker("service.cli.model.title", selection: modelSelection) {
                    Text(verbatim: catalogStore.defaultModelTitle).tag("")
                    ForEach(displayedModels) { item in
                        Text(verbatim: item.id).tag(item.id)
                    }
                }
                .labelsHidden()

                Button {
                    Task { await catalogStore.refresh() }
                } label: {
                    if catalogStore.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemSymbol: .arrowClockwise)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(catalogStore.isRefreshing)
                .help("service.cli.catalog.refresh")
                .accessibilityLabel("service.cli.catalog.refresh")
            }
        }
        .task {
            await catalogStore.refreshIfStale()
        }

        if let lastError = catalogStore.lastError, !lastError.isEmpty {
            Text(verbatim: lastError)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if !supportedEfforts.isEmpty {
            Picker("service.configuration.reasoning_effort.title", selection: effortSelection) {
                ForEach(supportedEfforts, id: \.self) { tier in
                    Text(CLIReasoningEffort.localizedTitle(for: tier)).tag(tier)
                }
            }
        }

        if let model = catalogStore.model(for: activeModelID), model.supportsFastMode == true {
            Picker("service.cli.speed.title", selection: $speed) {
                Text("service.cli.speed.default").tag(CLIResponseSpeed.automatic)
                Text("service.cli.speed.standard").tag(CLIResponseSpeed.standard)
                Text("service.cli.speed.fast").tag(CLIResponseSpeed.fast)
            }
            fastModeDetails(for: model)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Private

    @ObservedObject private var catalogStore: CLIModelCatalogStore

    private let service: CLIService
    @Default private var model: String
    @Default private var effort: String
    @Default private var speed: CLIResponseSpeed

    private var activeModelID: String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var displayedModels: [CLIModel] {
        var list = catalogStore.models
        let current = activeModelID
        if !current.isEmpty, !list.contains(where: { $0.id == current }) {
            list.append(CLIModel(id: current))
        }
        return list
    }

    private var supportedEfforts: [String] {
        catalogStore.model(for: activeModelID)?.supportedReasoningEfforts ?? []
    }

    private var modelSelection: Binding<String> {
        Binding(
            get: { activeModelID },
            set: { service.selectModel($0) }
        )
    }

    private var effortSelection: Binding<String> {
        Binding(
            get: {
                CLIReasoningEffort.resolvedEffort(saved: effort, supported: supportedEfforts)
                    ?? supportedEfforts.first ?? ""
            },
            set: { effort = $0 }
        )
    }

    private func fastModeDetails(for model: CLIModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch service.serviceType() {
            case .codexCLI:
                codexFastModeDetails(for: model.id)
                if let url =
                    URL(string: "https://learn.chatgpt.com/docs/pricing?codex-pricing-speed=fast#speed-multipliers") {
                    Link("service.cli.speed.pricing", destination: url)
                        .foregroundStyle(Color.accentColor)
                }
            case .claudeCode:
                let supported = ["claude-opus-5-5", "claude-opus-5", "claude-fable-5-2", "claude-mythos-5-2"]
                if supported.contains(model.id) || model.aliases.contains(where: supported.contains) {
                    Text("service.cli.speed.claude")
                }
                if let url = URL(string: "https://code.claude.com/docs/en/fast-mode#understand-the-cost-tradeoff") {
                    Link("service.cli.speed.pricing", destination: url)
                        .foregroundStyle(Color.accentColor)
                }
            default:
                EmptyView()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // Codex model/list describes generation speed. The pricing table separately lists usage multipliers.
    @ViewBuilder
    private func codexFastModeDetails(for id: String) -> some View {
        switch id {
        case "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.3-astra":
            codexRates(speed: "2×", usage: "2×")
        case "gpt-6-astra", "gpt-6.1-sol":
            codexRates(speed: "2×", usage: "2.5×")
        case "gpt-6-luna", "gpt-6-sol", "gpt-6.1-terra":
            codexRates(speed: "1.5×", usage: "2.5×")
        case "gpt-5.6-luna", "gpt-5.6-sol", "gpt-5.6-terra":
            Text("service.cli.speed.legacy")
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func codexRates(speed: String, usage: String) -> some View {
        Text(String(format: String(localized: "service.cli.speed.codex %@ %@"), speed, usage))
        // ChatGPT Business promotion through December 31, 2026.
        if Date.now < Date(timeIntervalSince1970: 1_798_761_600) {
            Text("service.cli.speed.business")
        }
    }
}
