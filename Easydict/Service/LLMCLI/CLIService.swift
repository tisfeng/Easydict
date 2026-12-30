//
//  CLIService.swift
//  Easydict
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Defaults
import Foundation

// MARK: - CLIResponseSpeed

enum CLIResponseSpeed: String, Defaults.Serializable {
    case automatic
    case standard
    case fast
}

// MARK: - CLIIdleLifetime

enum CLIIdleLifetime: Int, Defaults.Serializable {
    case tenMinutes = 600
    case oneHour = 3600
    case sixHours = 21600
    case forever = 0

    // MARK: Internal

    static let defaultLifetime = Self.sixHours
}

extension Defaults.Keys {
    static let copilotIdleLifetime = Key<CLIIdleLifetime>("copilotIdleLifetime", default: .defaultLifetime)
    static let agyIdleLifetime = Key<CLIIdleLifetime>("agyIdleLifetime", default: .defaultLifetime)
    static let claudeIdleLifetime = Key<CLIIdleLifetime>("claudeIdleLifetime", default: .defaultLifetime)
    static let codexIdleLifetime = Key<CLIIdleLifetime>("codexIdleLifetime", default: .defaultLifetime)
}

// MARK: - CLIService

/// Shared base class for all local LLM CLI translation services.
class CLIService: StreamService {
    // MARK: Public

    public override var observeKeys: [Defaults.Key<String>] { [] }

    public override func supportsOCR() -> Bool { true }

    public override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .agentCLI
    }

    public override func configurationListItems() -> Any? {
        CLIServiceSettings(service: self)
    }

    // MARK: Internal

    override var acceptsOCRImages: Bool {
        cliCatalogStore.model(for: model)?.supportsImages ?? true
    }

    override var streamUpdateInterval: TimeInterval { 0.08 }

    override var defaultModels: [String] { [""] }

    override var synchronizesModelWithSupportedModels: Bool { false }

    override var model: String {
        get { Defaults[modelKey].trimmingCharacters(in: .whitespacesAndNewlines) }
        set { Defaults[modelKey] = newValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    override var ocrTranslationConfiguration: [String] {
        [
            String(reflecting: type(of: self)),
            serviceTypeWithUniqueIdentifier(),
            uuid,
            model,
            Defaults[cliEffortDefaultsKey],
            Defaults[cliSpeedDefaultsKey].rawValue,
            String(enableCustomPrompt),
            String(enableStreaming),
        ]
    }

    @MainActor override var modelDisplayName: String {
        guard model.isEmpty else { return cliCatalogStore.displayName(for: model) }
        guard cliCatalogStore.lastUpdated != nil, let identifier = cliCatalogStore.resolvedDefaultModelID else {
            return I18nHelper.localizedString("service.cli.model.default")
        }
        return cliCatalogStore.displayName(for: identifier)
    }

    @MainActor override var selectableModels: [String] {
        var ids = [""] + cliCatalogStore.models.map(\.id)
        let current = model
        if !current.isEmpty, !ids.contains(current) {
            ids.append(current)
        }
        return ids
    }

    var idleLifetimeKey: Defaults.Key<CLIIdleLifetime> { fatalError(mustOverride) }

    /// Rounded physical footprint of an idle CLI subprocess, in MB.
    var idleMemoryEstimateMB: String { fatalError(mustOverride) }

    var cliCatalogStore: CLIModelCatalogStore { fatalError(mustOverride) }

    var cliEffortDefaultsKey: Defaults.Key<String> {
        serviceDefaultsKey(Self.effortConfigurationKey(for: serviceType()), defaultValue: "")
    }

    var cliNotInstalledKey: LocalizedStringResource { fatalError(mustOverride) }

    var cliSpeedDefaultsKey: Defaults.Key<CLIResponseSpeed> {
        serviceDefaultsKey(.responseSpeed, defaultValue: .automatic)
    }

    @MainActor
    override func modelSelectionTitle(for identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? cliCatalogStore.defaultModelTitle : cliCatalogStore.displayName(for: trimmed)
    }

    @MainActor
    override func selectModel(_ identifier: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if Defaults[modelKey] != trimmed {
            Defaults[modelKey] = trimmed
        }
        let savedEffort = Defaults[cliEffortDefaultsKey].trimmingCharacters(in: .whitespacesAndNewlines)
        if !savedEffort.isEmpty {
            let supported = cliCatalogStore.model(for: trimmed)?.supportedReasoningEfforts ?? []
            if !supported.contains(savedEffort) {
                Defaults[cliEffortDefaultsKey] = ""
            }
        }
    }

    static func effortConfigurationKey(for type: ServiceType) -> ServiceConfigurationKey {
        // Codex predates the shared CLI picker. Keep existing preferences readable.
        type == .codexCLI ? .reasoningEffort : .cliEffort
    }

    @MainActor
    static func enabledServiceTypes() -> Set<ServiceType> {
        Set([QueryWindowType.fixed, .mini, .main, .screenshotOverlay].flatMap { window in
            ServiceStore.shared.enabledServiceTypeIDs(window).map { ServiceIdentifier($0).serviceType }
        }).union(StreamSubscriptions.shared.httpCLIServiceTypes)
    }

    /// Use the published values directly: both publishers emit before their properties change.
    @MainActor
    static func observeHTTPServices() -> AnyCancellable {
        HTTPTranslationAccess.shared.activeCLIServiceTypes(listening: VaporServer.shared.$listener.map { $0 != nil })
            .sink { types in
                StreamSubscriptions.shared.httpCLIServiceTypes = types
                updateRuntimes()
            }
    }

    @MainActor
    static func updateRuntimes() {
        let enabled = enabledServiceTypes()
        ClaudeCodeRunner.configure(enabled: enabled.contains(.claudeCode))
        runtimeRevision += 1
        let revision = runtimeRevision
        CodexService.updateRuntime(enabled: enabled.contains(.codexCLI), revision: revision)
        Task {
            await GitHubCopilotACPClient.shared.configure(enabled: enabled.contains(.gitHubCopilot), revision: revision)
        }
        Task {
            await AntigravityCLI.configure(enabled: enabled.contains(.antigravityCLI), revision: revision)
        }
    }

    func collectOCRText(
        _ stream: AsyncThrowingStream<String, Error>, onDelta: @Sendable (String) -> ()
    ) async throws
        -> String {
        var result = ""
        for try await delta in stream {
            try Task.checkCancellation()
            result += delta
            onDelta(delta)
        }
        try Task.checkCancellation()
        return result
    }

    func resolvedCLIResponseSpeed(for modelID: String) -> CLIResponseSpeed {
        guard cliCatalogStore.model(for: modelID)?.supportsFastMode == true else { return .automatic }
        return Defaults[cliSpeedDefaultsKey]
    }

    func resolvedCLIReasoningEffort(for modelID: String) -> String? {
        let supported = cliCatalogStore.model(for: modelID)?.supportedReasoningEfforts ?? []
        return CLIReasoningEffort.resolvedEffort(saved: Defaults[cliEffortDefaultsKey], supported: supported)
    }

    func detectCLIBinaryPath() -> String? { nil }

    func setupCLISubscribers() {
        Defaults.publisher(nameKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                self?.notifyServiceConfigurationChanged()
            }
            .store(in: &cancellables)

        Publishers.Merge3(
            Defaults.publisher(modelKey, options: []).removeDuplicates().map { _ in () },
            Defaults.publisher(cliEffortDefaultsKey, options: []).removeDuplicates().map { _ in () },
            Defaults.publisher(cliSpeedDefaultsKey, options: []).removeDuplicates().map { _ in () }
        )
        .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
        .sink { [weak self] _ in
            self?.notifyServiceConfigurationChanged(autoQuery: true)
        }
        .store(in: &cancellables)
    }

    // MARK: Private

    // Actor messages from successive settings changes can arrive out of order.
    @MainActor private static var runtimeRevision = 0
}
