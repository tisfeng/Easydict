//
//  CLIServiceConfigurationView.swift
//  Easydict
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
        }

        #if AGENT_CLI_DEBUG
        if let channel = service.cliDebugChannel,
           let titleKey = service.cliDebugButtonTitleKey {
            Section {
                Button(LocalizedStringKey(titleKey)) {
                    CLIDebugWindowController.toggle(for: channel)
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
            showThinkTagContent: false
        )
    }

    // MARK: Private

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
            let resolved = await Task.detached(priority: .utility) { detect() }.value
            detectedPath = resolved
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
        self._effort = .init(service.cliEffortDefaultsKey)
    }

    // MARK: Internal

    var body: some View {
        LabeledContent("service.cli.model.title") {
            HStack(spacing: 8) {
                Picker("service.cli.model.title", selection: modelSelection) {
                    ForEach(displayedModels) { item in
                        Text(verbatim: item.displayName).tag(item.id)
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
    }

    // MARK: Private

    @ObservedObject private var catalogStore: CLIModelCatalogStore

    private let service: CLIService
    @Default private var model: String
    @Default private var effort: String

    private var activeModelID: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? catalogStore.defaultModelID : trimmed
    }

    private var displayedModels: [CLIModel] {
        var list = catalogStore.models
        let current = activeModelID
        if !current.isEmpty, !list.contains(where: { $0.id == current }) {
            list.append(CLIModel(id: current, displayName: current))
        }
        return list
    }

    private var supportedEfforts: [String] {
        catalogStore.model(for: activeModelID)?.supportedReasoningEfforts ?? []
    }

    private var modelSelection: Binding<String> {
        Binding(
            get: { activeModelID },
            set: { newValue in
                service.selectModel(newValue)
                if !effort.isEmpty {
                    let newSupported = catalogStore.model(for: newValue)?.supportedReasoningEfforts ?? []
                    if !newSupported.contains(effort) {
                        effort = ""
                    }
                }
            }
        )
    }

    private var effortSelection: Binding<String> {
        Binding(
            get: {
                CLIReasoningEffort.resolvedEffort(saved: effort, supported: supportedEfforts)
                    ?? supportedEfforts[0]
            },
            set: { effort = $0 }
        )
    }
}
