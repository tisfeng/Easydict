//
//  CodexServiceConfig.swift
//  Easydict
//
//  Created by Alfred on 2026/09/07.
//

import Combine
import Defaults
import Foundation

// MARK: - CodexLocalConfigSummary

/// Captures local CLI configuration fields relevant to model resolution and catalog trust.
struct CodexLocalConfigSummary: Equatable, Sendable {
    // MARK: Lifecycle

    init(
        model: String? = nil,
        modelProvider: String? = nil,
        reasoningEffort: String? = nil,
        openAIBaseURL: String? = nil,
        modelCatalogJSON: String? = nil,
        providerCatalogs: [String: ProviderCatalog] = [:]
    ) {
        self.model = Self.trimmedNonEmpty(model)
        self.modelProvider = Self.trimmedNonEmpty(modelProvider)
        self.reasoningEffort = Self.trimmedNonEmpty(reasoningEffort)
        self.openAIBaseURL = Self.trimmedNonEmpty(openAIBaseURL)
        self.modelCatalogJSON = Self.trimmedNonEmpty(modelCatalogJSON)
        self.providerCatalogs = providerCatalogs
    }

    init(configReadResponse object: [String: Any]) {
        let config = object["config"] as? [String: Any]
        var catalogs: [String: ProviderCatalog] = [:]
        if let rawProviders = config?["model_providers"] as? [String: Any] {
            for (name, value) in rawProviders {
                guard let providerConfig = value as? [String: Any],
                      let key = Self.trimmedNonEmpty(name) else { continue }
                catalogs[key] = ProviderCatalog(
                    baseURL: Self.trimmedNonEmpty(providerConfig["base_url"] as? String),
                    modelCatalogURL: Self.trimmedNonEmpty(providerConfig["model_catalog_url"] as? String)
                )
            }
        }
        self.init(
            model: config?["model"] as? String,
            modelProvider: config?["model_provider"] as? String,
            reasoningEffort: config?["model_reasoning_effort"] as? String,
            openAIBaseURL: config?["openai_base_url"] as? String,
            modelCatalogJSON: config?["model_catalog_json"] as? String,
            providerCatalogs: catalogs
        )
    }

    // MARK: Internal

    struct ProviderCatalog: Equatable, Sendable {
        let baseURL: String?
        let modelCatalogURL: String?
    }

    let model: String?
    let modelProvider: String?
    let reasoningEffort: String?
    let openAIBaseURL: String?
    let modelCatalogJSON: String?
    let providerCatalogs: [String: ProviderCatalog]

    var effectiveProvider: String { modelProvider ?? "openai" }

    /// Fingerprint of provider/endpoint/catalog settings used to invalidate cached model lists.
    var catalogIdentity: String {
        let provider = providerCatalogs[effectiveProvider]
        return [
            effectiveProvider,
            openAIBaseURL ?? "",
            modelCatalogJSON ?? "",
            provider?.baseURL ?? "",
            provider?.modelCatalogURL ?? "",
        ].joined(separator: "|")
    }

    /// Trusts `model/list` capabilities only when startup/current routing and catalog match a trusted source.
    func hasTrustedCatalog(
        forThreadProvider threadProvider: String? = nil,
        startupConfig: Self?
    )
        -> Bool {
        if let startupConfig, startupConfig.catalogIdentity != catalogIdentity {
            return false
        }
        let configuredProvider = effectiveProvider
        if let threadProvider = Self.trimmedNonEmpty(threadProvider), threadProvider != configuredProvider {
            return false
        }
        if modelCatalogJSON != nil {
            return startupConfig != nil
        }
        if providerCatalogs[configuredProvider]?.modelCatalogURL != nil {
            return true
        }
        if configuredProvider == "openai",
           openAIBaseURL == nil,
           providerCatalogs["openai"]?.baseURL == nil {
            return true
        }
        return false
    }

    // MARK: Private

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - CodexLocalEffortResolution

/// Resolved reasoning effort action for one local Codex CLI request.
enum CodexLocalEffortResolution: Equatable, Sendable {
    case useInherited
    case passThroughExplicit(String)
    case override(String)
    case unsupported
}

// MARK: - CodexServiceConfig

/// Captures mode and model settings without invoking StreamService's model getter.
/// Fixed storage keys keep managed settings separate from the external CLI values.
struct CodexServiceConfig: Equatable {
    // MARK: Lifecycle

    init(uuid: String) {
        self.uuid = uuid
        self.mode = Defaults[CodexAccessMode.key(uuid: uuid)]
        self.model = Defaults[Self.modelKey(uuid: uuid, mode: mode)]
        self.effort = Defaults[Self.effortKey(uuid: uuid, mode: mode)]
    }

    // MARK: Internal

    let uuid: String
    let mode: CodexAccessMode
    let model: String
    let effort: CodexReasoningEffort

    static func reasoningEfforts(
        mode: CodexAccessMode,
        model: String,
        localModels: [CodexAppServer.LocalModel] = [],
        configuredModel: String? = nil
    )
        -> [CodexReasoningEffort] {
        switch mode {
        case .localCLI:
            let modelEfforts = localModel(model, configuredModel: configuredModel, in: localModels)?
                .efforts.filter { $0 != .default } ?? []
            return [.default] + modelEfforts
        case .managed:
            return [.default] + (CodexRuntime.bundledCatalog?.models.first { $0.slug == model }?
                .supported_reasoning_levels.compactMap { CodexReasoningEffort(rawValue: $0.effort) } ?? [])
        }
    }

    /// Resolves the target local model in priority order: explicit override -> CLI config -> unique default.
    static func localModel(
        _ model: String,
        configuredModel: String? = nil,
        in models: [CodexAppServer.LocalModel]
    )
        -> CodexAppServer.LocalModel? {
        if let explicitModel = trimmedNonEmpty(model) {
            return models.first { $0.identifier == explicitModel }
        }
        if let configured = trimmedNonEmpty(configuredModel) {
            return models.first { $0.identifier == configured }
        }
        let defaultModels = models.filter(\.isDefault)
        return defaultModels.count == 1 ? defaultModels[0] : nil
    }

    /// Resolves the request effort against trusted model capabilities without mutating saved settings.
    static func resolveLocalEffort(
        explicitEffort: String?,
        inheritedEffort: String?,
        model: CodexAppServer.LocalModel?,
        catalogTrusted: Bool
    )
        -> CodexLocalEffortResolution {
        let explicit = trimmedNonEmpty(explicitEffort)
        let inherited = trimmedNonEmpty(inheritedEffort)
        guard catalogTrusted, let model, !model.supportedEfforts.isEmpty else {
            return explicit.map { .passThroughExplicit($0) } ?? .useInherited
        }

        let supported = model.supportedEfforts
        let catalogDefault = trimmedNonEmpty(model.defaultReasoningEffort)

        func fallback(preferLow: Bool) -> CodexLocalEffortResolution {
            let candidates = preferLow
                ? ["low", catalogDefault].compactMap { $0 }
                : [catalogDefault, "low"].compactMap { $0 }
            if let resolved = candidates.first(where: { supported.contains($0) }) {
                return .override(resolved)
            }
            return .unsupported
        }

        func resolveDefaultRule() -> CodexLocalEffortResolution {
            guard let inherited else { return .useInherited }
            if supported.contains(inherited) { return .useInherited }
            return fallback(preferLow: inherited == "minimal")
        }

        guard let explicit else {
            return resolveDefaultRule()
        }
        if supported.contains(explicit) {
            return .override(explicit)
        }
        if explicit == "minimal" {
            return fallback(preferLow: true)
        }
        return resolveDefaultRule()
    }

    static func modelKey(uuid: String, mode: CodexAccessMode) -> Defaults.Key<String> {
        serivceConfigurationKey(
            mode == .managed ? .codexManagedModel : .model,
            serviceType: .codexCLI,
            id: uuid,
            defaultValue: mode == .managed ? CodexRuntime.defaultModel : ""
        )
    }

    static func effortKey(uuid: String, mode: CodexAccessMode) -> Defaults.Key<CodexReasoningEffort> {
        serivceConfigurationKey(
            mode == .managed ? .codexManagedReasoningEffort : .reasoningEffort,
            serviceType: .codexCLI,
            id: uuid,
            defaultValue: .default
        )
    }

    // MARK: Private

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
