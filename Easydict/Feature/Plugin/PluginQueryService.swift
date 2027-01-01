//
//  PluginQueryService.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginDefinition

/// Direct descriptor for a JavaScript-backed translation plugin (used for standalone runtime execution and tests).
struct PluginDefinition: Equatable, Sendable {
    var id: String
    var displayName: String
    var script: String
    var networkPolicy = PluginNetworkPolicy()
    var timeoutSeconds: TimeInterval = PluginXPCConstants.defaultTimeoutSeconds
    var apiKeyRequirement: ServiceAPIKeyRequirement = .none
    var iconURL: URL?
    var options: [String: PluginOptionValue] = [:]
    var allowDirectSecretRead = false
    var supportedLanguages: [String]?
    var isStreaming = false
    var permissions = PluginPermissions()

    var serviceType: ServiceType { ServiceType(rawValue: "plugin.\(id)") }
}

// MARK: - PluginQueryService

/// Bridges a JavaScript plugin running in `PluginRunner.xpc` into Easydict's `QueryService` lifecycle,
/// enforcing `PluginManager` authorization (`installed`/`enabled` + `PluginInvocationSource`),
/// `Task` cancellation, `resultGeneration` stale-result protection, and `PluginResultMapper` conversion.
final class PluginQueryService: QueryService {
    // MARK: Lifecycle

    /// Creates a plugin service backed by `PluginManager` (production path for installed plugins).
    init(
        pluginID: String,
        pluginManager: PluginManager = .shared
    ) {
        self.pluginID = pluginID
        self.pluginManager = pluginManager
        self.standaloneDefinition = nil
        self.runtime = pluginManager.runtime
        super.init()
    }

    /// Creates a standalone plugin service from an explicit `PluginDefinition` (for direct runtime tests).
    init(
        definition: PluginDefinition,
        runtime: PluginRuntimeManaging = PluginRuntimeManager.shared
    ) {
        self.pluginID = definition.id
        self.pluginManager = nil
        self.standaloneDefinition = definition
        self.runtime = runtime
        super.init()
    }

    required public init() {
        self.pluginID = ""
        self.pluginManager = .shared
        self.standaloneDefinition = nil
        self.runtime = PluginRuntimeManager.shared
        super.init()
    }

    // MARK: Public

    public override var enabledAutoQuery: Bool {
        get {
            if let pluginManager {
                guard case .success = pluginManager.canExecute(pluginID: pluginID, source: .automaticQuery) else {
                    return false
                }
            }
            return super.enabledAutoQuery
        }
        set {
            super.enabledAutoQuery = newValue
        }
    }

    public override func serviceType() -> ServiceType {
        if let standaloneDefinition {
            return standaloneDefinition.serviceType
        }
        return ServiceType(rawValue: "plugin.\(pluginID)")
    }

    public override func name() -> String {
        if let standaloneDefinition {
            return standaloneDefinition.displayName
        }
        if let record = pluginManager?.plugin(id: pluginID) {
            return record.manifest.primaryService?.name ?? record.manifest.name
        }
        return pluginID
    }

    public override func serviceIcon() -> ServiceIcon {
        if let standaloneDefinition {
            if let iconURL = standaloneDefinition.iconURL,
               (try? PluginIconValidator.validatePNG(at: iconURL)) != nil {
                return .plugin(iconURL)
            }
            return .system(ServiceIcon.defaultPluginFallbackSymbol)
        }
        return pluginManager?.serviceIcon(for: pluginID) ?? .system(ServiceIcon.defaultPluginFallbackSymbol)
    }

    public override func isStream() -> Bool {
        if let standaloneDefinition {
            return standaloneDefinition.isStreaming
        }
        return pluginManager?.plugin(id: pluginID)?.manifest.primaryService?.isStreaming ?? false
    }

    public override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        if let standaloneDefinition {
            return standaloneDefinition.apiKeyRequirement
        }
        return pluginManager?.plugin(id: pluginID)?.manifest.apiKeyRequirement ?? .none
    }

    public override func hasPrivateAPIKey() -> Bool {
        guard let pluginManager, let record = pluginManager.plugin(id: pluginID) else { return false }
        let required = record.manifest.secretOptionFields.filter(\.isRequired)
        return !required.isEmpty && required.allSatisfy {
            pluginManager.hasSecret(key: $0.key, pluginID: pluginID)
        }
    }

    public override func supportedQueryType() -> QueryTextType {
        guard let capabilities = pluginManager?.plugin(id: pluginID)?.manifest.primaryService?.capabilities else {
            return super.supportedQueryType()
        }
        var types: QueryTextType = []
        if capabilities.contains(.translate) { types.formUnion([.translation, .sentence]) }
        if capabilities.contains(.dictionary) { types.insert(.dictionary) }
        return types
    }

    public override func intelligentQueryTextType() -> QueryTextType {
        supportedQueryType()
    }

    public override func configurationListItems() -> Any? {
        PluginOptionsView(service: self)
    }

    public override func languageCode(forLanguage language: TranslationLanguage) -> String? {
        language == .auto ? "auto" : language.code
    }

    public override func languageEnum(fromCode code: String) -> TranslationLanguage {
        PluginResultMapper.defaultLanguageResolver(code)
    }

    public override func cancelStream() {
        let activeID = requestLock.withLock { () -> String? in
            let current = activeRequestID
            activeRequestID = nil
            return current
        }
        if let activeID {
            runtime.cancel(requestID: activeID)
        }
    }

    public override func validate() async -> QueryResult {
        let previousSource = invocationSource
        invocationSource = .settingsValidation
        defer { invocationSource = previousSource }

        resetServiceResult()
        let supportedLanguages = standaloneDefinition?.supportedLanguages
            ?? pluginManager?.plugin(id: pluginID)?.manifest.primaryService?.supportedLanguages
        let sample = Self.validationQuery(for: supportedLanguages)

        var latestResult = result ?? QueryResult()
        do {
            for try await streamedResult in translateStream(sample.text, from: sample.from, to: sample.to) {
                latestResult = streamedResult
            }
        } catch {
            latestResult = result ?? latestResult
            if latestResult.error == nil {
                latestResult.error = QueryError.queryError(from: error)
            }
        }
        return latestResult
    }

    public override func translateStream(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> AsyncThrowingStream<QueryResult, Error> {
        guard isStream() else {
            return super.translateStream(text, from: from, to: to)
        }

        let source = invocationSource
        let generation = updateResultLock.withLock { resultGeneration }

        return AsyncThrowingStream { [weak self] continuation in
            let task = Task {
                guard let self else {
                    continuation.finish()
                    return
                }
                do {
                    let finalResult = try await self.executeStreamingTranslation(
                        StreamExecutionInput(
                            text: text,
                            from: from,
                            to: to,
                            source: source,
                            expectedGeneration: generation
                        ),
                        onUpdate: { updatedResult in
                            continuation.yield(updatedResult)
                        }
                    )
                    self.updateResultLock.withLock {
                        if self.resultGeneration == generation, !Task.isCancelled {
                            continuation.yield(finalResult)
                        }
                        continuation.finish()
                    }
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    self.updateResultLock.withLock {
                        guard self.resultGeneration == generation, !Task.isCancelled else {
                            continuation.finish()
                            return
                        }
                        let errorResult = self.result ?? QueryResult()
                        if errorResult.error == nil {
                            errorResult.error = QueryError.queryError(from: error)
                        }
                        errorResult.isStreamFinished = true
                        self.result = errorResult
                        continuation.yield(errorResult)
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public override func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        try await translate(text, from: from, to: to, source: invocationSource)
    }

    /// Selects a language-appropriate test query based on a plugin's declared `supportedLanguages`
    /// so English-only plugins (e.g. Example Dictionary) are validated with `"apple"` instead of Chinese text.
    public static func validationQuery(
        for supportedLanguages: [String]?
    )
        -> (text: String, from: TranslationLanguage, to: TranslationLanguage) {
        guard let supportedLanguages, !supportedLanguages.isEmpty else {
            return ("曾经沧海难为水", .simplifiedChinese, .english)
        }

        let resolvedLanguages = supportedLanguages
            .filter { $0.lowercased() != "auto" }
            .map { PluginResultMapper.defaultLanguageResolver($0) }
            .filter { $0 != .auto }

        guard let firstLanguage = resolvedLanguages.first else {
            return ("曾经沧海难为水", .simplifiedChinese, .english)
        }

        if resolvedLanguages.contains(.simplifiedChinese) {
            let target = resolvedLanguages.contains(.english)
                ? TranslationLanguage.english
                : (resolvedLanguages.first(where: { $0 != .simplifiedChinese }) ?? .english)
            return ("曾经沧海难为水", .simplifiedChinese, target)
        }

        if resolvedLanguages.contains(.english) {
            let target = resolvedLanguages.first(where: { $0 != .english }) ?? .english
            return ("apple", .english, target)
        }

        let sampleText = sampleValidationText(for: firstLanguage)
        let target = resolvedLanguages.dropFirst().first ?? .english
        return (sampleText, firstLanguage, target)
    }

    // MARK: Internal

    let pluginID: String

    /// Explicit invocation source for the next query. Defaults to `.manualQuery`.
    var invocationSource: PluginInvocationSource = .manualQuery

    /// A previously rendered result may outlive its plugin or its network permission.
    func pronunciationPolicy() throws -> PluginNetworkPolicy {
        var policy: PluginNetworkPolicy
        if let pluginManager {
            let record = try pluginManager.canExecute(pluginID: pluginID, source: .manualQuery).get()
            policy = record.manifest.makeNetworkPolicy()
        } else {
            policy = standaloneDefinition?.networkPolicy ?? PluginNetworkPolicy()
        }
        policy.requiresHTTPS = true
        return policy
    }

    func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        source: PluginInvocationSource
    ) async throws
        -> QueryResult {
        try Task.checkCancellation()

        let executionConfig = try resolveExecutionConfig(for: source)
        let expectedGeneration = QueryService.queryGeneration ?? updateResultLock.withLock { resultGeneration }
        let requestID = UUID().uuidString

        let previousID = requestLock.withLock { () -> String? in
            let old = activeRequestID
            activeRequestID = requestID
            return old
        }
        if let previousID {
            runtime.cancel(requestID: previousID)
        }

        defer {
            requestLock.withLock {
                if activeRequestID == requestID {
                    activeRequestID = nil
                }
            }
        }

        let request = makeExecutionRequest(
            requestID: requestID,
            text: text,
            from: from,
            to: to,
            config: executionConfig
        )

        let pluginResult: PluginTranslateResult
        do {
            pluginResult = try await withTaskCancellationHandler {
                try await runtime.execute(
                    request,
                    networkPolicy: executionConfig.networkPolicy,
                    permissions: executionConfig.permissions
                )
            } onCancel: { [weak self] in
                self?.runtime.cancel(requestID: requestID)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PluginError {
            throw mapPluginError(error)
        }

        try Task.checkCancellation()

        return try updateResultLock.withLock {
            // Drop stale responses if a newer query has already reset or superseded this service.
            guard resultGeneration == expectedGeneration, !Task.isCancelled else {
                throw CancellationError()
            }

            let currentResult = result ?? QueryResult()
            PluginResultMapper.apply(
                pluginResult,
                queryText: text,
                from: from,
                to: to,
                into: currentResult,
                networkPolicy: executionConfig.networkPolicy,
                resolveLanguage: { [weak self] code in
                    self?.languageEnum(fromCode: code) ?? PluginResultMapper.defaultLanguageResolver(code)
                }
            )
            result = currentResult
            return currentResult
        }
    }

    // MARK: Private

    private let pluginManager: PluginManager?
    private let standaloneDefinition: PluginDefinition?
    private let runtime: PluginRuntimeManaging
    private let requestLock = NSLock()
    private var activeRequestID: String?
}

// MARK: - Streaming & Config Helpers

extension PluginQueryService {
    private struct ExecutionConfig {
        let script: String
        let networkPolicy: PluginNetworkPolicy
        let timeoutSeconds: TimeInterval
        let options: [String: PluginOptionValue]
        let pluginVersion: String
        let allowDirectSecretRead: Bool
        let permissions: PluginPermissions
    }

    private struct StreamExecutionInput {
        let text: String
        let from: TranslationLanguage
        let to: TranslationLanguage
        let source: PluginInvocationSource
        let expectedGeneration: UInt
    }

    private final class StreamAccumulator: @unchecked Sendable {
        // MARK: Internal

        func apply(_ chunk: PluginStreamChunk) -> (String, String?) {
            lock.withLock {
                if let delta = chunk.delta {
                    text += delta
                } else if let fullText = chunk.text {
                    text = fullText
                }
                if let lang = chunk.detectedLanguage, !lang.isEmpty {
                    detectedLanguage = lang
                }
                return (text, detectedLanguage)
            }
        }

        // MARK: Private

        private let lock = NSLock()
        private var text = ""
        private var detectedLanguage: String?
    }

    private static func sampleValidationText(for language: TranslationLanguage) -> String {
        switch language {
        case .simplifiedChinese: "曾经沧海难为水"
        case .traditionalChinese: "曾經滄海難為水"
        case .english: "apple"
        case .japanese: "りんご"
        case .korean: "사과"
        case .french: "bonjour"
        case .german: "Apfel"
        case .spanish: "manzana"
        default: "hello"
        }
    }

    private func makeExecutionRequest(
        requestID: String,
        text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        config: ExecutionConfig
    )
        -> PluginExecutionRequest {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let locale = Locale.current.identifier
        let query = PluginTranslateQuery(
            text: text,
            from: languageCode(forLanguage: from) ?? from.rawValue,
            to: languageCode(forLanguage: to) ?? to.rawValue,
            context: PluginQueryContext(
                isWord: !text.trimmingCharacters(in: .whitespacesAndNewlines).contains(" "),
                appLocale: locale
            )
        )
        let env = PluginRuntimeEnv(
            appVersion: appVersion,
            pluginId: pluginID,
            pluginVersion: config.pluginVersion,
            apiVersion: 1,
            locale: locale,
            platform: "macos"
        )
        return PluginExecutionRequest(
            requestID: requestID,
            pluginID: pluginID,
            script: config.script,
            query: query,
            timeoutSeconds: config.timeoutSeconds,
            env: env,
            options: config.options,
            allowDirectSecretRead: config.allowDirectSecretRead
        )
    }

    private func executeStreamingTranslation(
        _ input: StreamExecutionInput,
        onUpdate: @escaping @Sendable (QueryResult) -> ()
    ) async throws
        -> QueryResult {
        try Task.checkCancellation()

        let executionConfig = try resolveExecutionConfig(for: input.source)
        let requestID = UUID().uuidString

        let previousID = requestLock.withLock { () -> String? in
            let old = activeRequestID
            activeRequestID = requestID
            return old
        }
        if let previousID {
            runtime.cancel(requestID: previousID)
        }
        defer {
            requestLock.withLock {
                if activeRequestID == requestID {
                    activeRequestID = nil
                }
            }
        }

        let accumulator = StreamAccumulator()
        let request = makeExecutionRequest(
            requestID: requestID,
            text: input.text,
            from: input.from,
            to: input.to,
            config: executionConfig
        )

        let pluginResult: PluginTranslateResult
        do {
            pluginResult = try await withTaskCancellationHandler {
                try await runtime.executeStream(
                    request,
                    networkPolicy: executionConfig.networkPolicy,
                    permissions: executionConfig.permissions,
                    onChunk: { [weak self] chunk in
                        guard let self else { return }
                        let currentSnapshot = accumulator.apply(chunk)
                        if let updated = applyStreamSnapshot(currentSnapshot, input: input) {
                            onUpdate(updated)
                        }
                    }
                )
            } onCancel: { [weak self] in
                self?.runtime.cancel(requestID: requestID)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PluginError {
            throw mapPluginError(error)
        }

        try Task.checkCancellation()

        return try updateResultLock.withLock {
            guard resultGeneration == input.expectedGeneration, !Task.isCancelled else {
                throw CancellationError()
            }
            let currentResult = result ?? QueryResult()
            PluginResultMapper.apply(
                pluginResult,
                queryText: input.text,
                from: input.from,
                to: input.to,
                into: currentResult,
                networkPolicy: executionConfig.networkPolicy,
                resolveLanguage: { [weak self] code in
                    self?.languageEnum(fromCode: code) ?? PluginResultMapper.defaultLanguageResolver(code)
                }
            )
            currentResult.isStreamFinished = true
            result = currentResult
            return currentResult
        }
    }

    private func applyStreamSnapshot(
        _ snapshot: (String, String?),
        input: StreamExecutionInput
    )
        -> QueryResult? {
        updateResultLock.withLock {
            guard resultGeneration == input.expectedGeneration, !Task.isCancelled else {
                return nil
            }
            let current = result ?? QueryResult()
            current.queryText = input.text
            current.from = input.from
            current.to = input.to
            current.error = nil
            if let code = snapshot.1 {
                let resolved = languageEnum(fromCode: code)
                if resolved != .auto {
                    current.from = resolved
                }
            }
            current.translatedResults = [snapshot.0]
            current.isStreamFinished = false
            result = current
            return current
        }
    }

    private func resolveExecutionConfig(for source: PluginInvocationSource) throws -> ExecutionConfig {
        if let pluginManager {
            let record: PluginRecord
            switch pluginManager.canExecute(pluginID: pluginID, source: source) {
            case let .success(authorizedRecord):
                record = authorizedRecord
            case let .failure(authError):
                throw QueryError.error(type: .api, message: authError.localizedDescription)
            }

            let script: String
            do {
                script = try pluginManager.script(for: pluginID)
            } catch {
                throw QueryError.error(type: .api, message: error.localizedDescription)
            }

            let timeoutSeconds: TimeInterval = (record.manifest.primaryService?.isStreaming == true)
                ? PluginXPCConstants.maxTimeoutSeconds
                : PluginXPCConstants.defaultTimeoutSeconds

            return ExecutionConfig(
                script: script,
                networkPolicy: record.manifest.makeNetworkPolicy(),
                timeoutSeconds: timeoutSeconds,
                options: pluginManager.options(for: pluginID),
                pluginVersion: record.manifest.version,
                allowDirectSecretRead: record.manifest.requiresDirectSecretRead && record.approvedDirectSecretRead,
                permissions: pluginManager.effectivePermissions(for: record)
            )
        }

        if let standaloneDefinition {
            return ExecutionConfig(
                script: standaloneDefinition.script,
                networkPolicy: standaloneDefinition.networkPolicy,
                timeoutSeconds: standaloneDefinition.timeoutSeconds,
                options: standaloneDefinition.options,
                pluginVersion: "1.0.0",
                allowDirectSecretRead: standaloneDefinition.allowDirectSecretRead,
                permissions: standaloneDefinition.permissions
            )
        }

        throw QueryError.error(type: .unsupportedServiceType, message: "Plugin '\(pluginID)' is unavailable.")
    }

    private func mapPluginError(_ error: PluginError) -> Error {
        switch error.code {
        case .cancelled:
            CancellationError()
        case .timeout:
            QueryError.error(type: .timeout, message: error.message)
        default:
            QueryError.error(type: .api, message: error.message)
        }
    }
}
