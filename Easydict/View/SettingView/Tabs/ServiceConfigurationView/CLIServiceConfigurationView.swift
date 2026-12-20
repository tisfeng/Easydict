//
//  CLIServiceConfigurationView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - CLIServiceConfigurationView

/// Unified configuration view shared by all local LLM CLI translation services.
struct CLIServiceConfigurationView: View {
    // MARK: Lifecycle

    init(service: CLIService) {
        self.service = service
        self._lifetime = .init(service.idleLifetimeKey)
    }

    // MARK: Internal

    var body: some View {
        let serviceID = service.serviceTypeWithUniqueIdentifier()
        Section {
            CLIInstallationStatusRow(service: service)
                .id(serviceID)
        }

        Section {
            CLIModelConfigurationRows(service: service, catalogStore: service.cliCatalogStore)
                .id(serviceID)
            Picker("service.cli.idle.title", selection: $lifetime) {
                Text("service.cli.idle.ten_minutes").tag(CLIIdleLifetime.tenMinutes)
                Text("service.cli.idle.hour").tag(CLIIdleLifetime.oneHour)
                Text("service.cli.idle.six_hours").tag(CLIIdleLifetime.sixHours)
                Text("service.cli.idle.forever").tag(CLIIdleLifetime.forever)
            }
            .onChange(of: lifetime) { _ in CLIService.updateRuntimes() }

            Text("service.cli.idle.help \(service.name()) \(memoryEstimate)")
                .font(.caption)
                .foregroundStyle(.secondary)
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

    @Default private var lifetime: CLIIdleLifetime
    private let service: CLIService

    /// Rounded physical footprints of idle CLI subprocesses, in MB.
    private var memoryEstimate: String {
        switch service {
        case is AntigravityCLIService: "120–170"
        case is GitHubCopilotService: "60"
        case is ClaudeCodeService: "40"
        default: "50"
        }
    }
}

// MARK: - CLIInstallationStatusRow

private struct CLIInstallationStatusRow: View {
    // MARK: Lifecycle

    init(service: CLIService) {
        self.service = service
        self._model = .init(service.modelKey)
        self._speed = .init(service.cliSpeedDefaultsKey)
        self._effort = .init(service.cliEffortDefaultsKey)
        self._custom = .init(service.enableCustomPromptKey)
        self._systemPrompt = .init(service.systemPromptKey)
        self._userPrompt = .init(service.userPromptKey)
    }

    // MARK: Internal

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: service.name())
                if let path, !path.isEmpty {
                    Text(verbatim: path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(path)
                } else if path != nil {
                    Text(LocalizedStringKey(service.cliNotInstalledKey))
                        .font(.caption)
                }
            }
            Spacer()
            if let path {
                HStack(spacing: 4) {
                    if !path.isEmpty {
                        Image(systemSymbol: .checkmarkCircleFill)
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                    }
                    Text(LocalizedStringKey(path.isEmpty ? "service.cli.missing" : "service.cli.installed"))
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .fixedSize()
                .padding(.trailing, 4)
            }
            if path == nil || validating {
                ProgressView().controlSize(.small)
            } else if path == "" {
                if let installationURL {
                    Link("service.cli.install", destination: installationURL)
                }
                Button("service.cli.retry") { detectionID = UUID() }
            } else {
                Button("service.cli.verify") { validating = true }
                    .help("service.cli.verify.help")
            }
        }
        .task(id: detectionID) {
            path = nil
            let found = await Task.detached(priority: .utility) { [service] in service.detectCLIBinaryPath() }.value
            if !Task.isCancelled { path = found ?? "" }
        }
        .onChange(of: configuration) { _ in
            elapsed = nil
            failure = nil
            validating = false
        }
        .onReceive(servicePaneDidHide) {
            validating = false
        }
        .task(id: validating) {
            if validating { await validate() }
        }

        if let elapsed {
            Label("service.cli.verified \(elapsed)", systemSymbol: .checkmarkCircleFill)
                .font(.caption)
                .foregroundStyle(.green)
        } else if let failure {
            DisclosureGroup("service.cli.failed") {
                Text(verbatim: failure)
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: Private

    @Environment(\.servicePaneDidHide) private var servicePaneDidHide
    @State private var path: String?
    @State private var detectionID = UUID()
    @State private var validating = false
    @State private var elapsed: String?
    @State private var failure: String?

    private let service: CLIService
    @Default private var model: String
    @Default private var speed: CLIResponseSpeed
    @Default private var effort: String
    @Default private var custom: Bool
    @Default private var systemPrompt: String
    @Default private var userPrompt: String

    private var installationURL: URL? {
        switch service {
        case is AntigravityCLIService: URL(string: "https://antigravity.google/docs/cli/getting-started")
        case is GitHubCopilotService: URL(string: "https://github.com/github/copilot-cli#installation")
        case is ClaudeCodeService: URL(string: "https://code.claude.com/docs/en/setup")
        default: URL(string: "https://github.com/openai/codex#quickstart")
        }
    }

    private var configuration: [String] {
        [model, speed.rawValue, effort]
            + (custom ? [systemPrompt, userPrompt] : [])
    }

    @MainActor
    private func validate() async {
        elapsed = nil
        failure = nil
        let start = ProcessInfo.processInfo.systemUptime
        var first: TimeInterval?
        do {
            let probe = type(of: service).init()
            probe.uuid = service.uuid
            for try await result in probe.translateStream("曾经沧海难为水", from: .simplifiedChinese, to: .english) {
                if let error = result.error { throw error }
                if first == nil, let text = result.translatedText,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    first = ProcessInfo.processInfo.systemUptime - start
                }
            }
            guard !Task.isCancelled else { return }
            if let first {
                elapsed = first.formatted(.number.precision(.fractionLength(2)))
            } else {
                failure = String(localized: "service.cli.empty")
            }
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
        validating = false
    }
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
                        Text(verbatim: catalogStore.displayName(for: item.id)).tag(item.id)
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
