//
//  QueryService.swift
//  Easydict
//
//  Created by tisfeng on 2025/03/09.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - ServiceAPIKeyRequirement

public enum ServiceAPIKeyRequirement: Equatable {
    /// No API key is needed; all requests can be made without authentication.
    case none
    /// API key is required, but the service provider offers a built-in key for users to use out of the box.
    case builtIn
    /// API key is required and users must provide their own key to use the service.
    case userProvided
    /// Service invoked via an AI agent CLI tool (e.g. Claude Code, Codex CLI, Gemini CLI).
    /// The CLI manages its own credentials; no API key is configured in the app.
    case agentCLI

    // MARK: Internal

    /// Whether this service requires an API key for requests.
    var requiresKeyForRequest: Bool {
        self != .none && self != .agentCLI
    }

    /// Whether this service needs the user to provide an API key.
    var needsUserProvidedKey: Bool {
        self == .userProvided
    }
}

// MARK: - QueryService

open class QueryService {
    // MARK: Lifecycle

    required public init() {
        self.queryModel = QueryModel()
    }

    // MARK: Open

    open var uuid: String = ""
    open var enabled: Bool = true

    open var queryType: QueryTextType = []
    open var windowType: QueryWindowType = .main

    open var queryModel: QueryModel {
        didSet {
            result?.queryModel = queryModel
        }
    }

    open var result: QueryResult! {
        didSet {
            guard let result else { return }

            result.serviceTypeWithUniqueIdentifier = serviceTypeWithUniqueIdentifier()
            result.queryModel = queryModel
            resultDidUpdate(result)
        }
    }

    open var enabledQuery: Bool {
        get { storedEnabledQuery }
        set {
            storedEnabledQuery = newValue
            ServiceStore.shared.setEnabledQuery(
                newValue,
                serviceType: serviceType(),
                serviceId: uuid,
                windowType: windowType
            )
        }
    }

    open var enabledAutoQuery: Bool {
        get {
            if serviceUsageStatus() == .alwaysOff {
                return false
            }

            if AppConfiguration.shared.intelligentQueryModeForWindowType(windowType) {
                let queryType = queryModel.queryText.queryType(
                    language: queryModel.queryFromLanguage,
                    maxWordCount: 1
                )

                return intelligentQueryTextType().contains(queryType)
            }

            return true
        }
        set { storedEnabledAutoQuery = newValue }
    }

    /// Whether a text query can publish incremental results with the current service configuration.
    open var deliversIncrementalTextResults: Bool { isStream() }

    open func languageCode(forLanguage language: TranslationLanguage) -> String? {
        languageCodes[language]
    }

    open func languageEnum(fromCode code: String) -> TranslationLanguage {
        // Some providers use "zh" for both scripts. Resolve ties in the app's language order.
        let codes = languageCodes
        return TranslationLanguage.allCases.first { codes[$0] == code } ?? .auto
    }

    /// Preprocess a query and return the result when handled.
    open func prehandleQueryText(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> (Bool, QueryResult) {
        // Standalone service calls supply their own input. A window stream already has a
        // model and must never replace its original text with a processed query.
        if queryModel.queryText != text { queryModel.inputText = text }
        return try prepareQuery(text, from: from, to: to)
    }

    /// Get TTS language code.
    /// - Parameters:
    ///   - language: Text language.
    ///   - accent: English accent, such as en-US, en-GB.
    open func getTTSLanguageCode(_ language: TranslationLanguage, accent: String?) -> String {
        var currentLanguage = language
        if currentLanguage == .classicalChinese {
            currentLanguage = .simplifiedChinese
        }

        return languageCode(forLanguage: currentLanguage) ?? ""
    }

    @discardableResult
    open func resetServiceResult() -> QueryResult {
        updateResultLock.lock()
        defer { updateResultLock.unlock() }
        let currentResult = result ?? QueryResult()
        // Invalidate any in-flight stream before reusing the same result object.
        resultGeneration += 1
        currentResult.reset()

        result = currentResult
        return currentResult
    }

    /// Starts a query using async/await and returns the final result.
    ///
    /// - NOTE: This function only returns the final result. For incremental results, use `startQueryStream(_:)`.
    open func startQuery(_ queryModel: QueryModel) async throws -> QueryResult {
        self.queryModel = queryModel

        let queryText = queryModel.queryText
        let fromLanguage = queryModel.queryFromLanguage
        let targetLanguage = queryModel.queryTargetLanguage

        let (handled, prehandleResult) = try await prehandleQueryText(
            queryText,
            from: fromLanguage,
            to: targetLanguage
        )
        if handled {
            return prehandleResult
        }

        return try await translate(queryText, from: fromLanguage, to: targetLanguage)
    }

    /// Starts a query and reports incremental results on the main thread.
    ///
    /// - NOTE: The completionHandler will be called many time for stream service.
    open func startQueryStream(
        _ queryModel: QueryModel,
        completionHandler: @escaping (QueryResult, Error?) -> ()
    ) {
        let generation = updateResultLock.withLock { resultGeneration }
        let stream = startQueryStream(queryModel, generation: generation)
        let task = Task { [weak self] in
            guard let self else { return }
            var didYieldError = false
            do {
                for try await result in stream {
                    if result.error != nil { didYieldError = true }
                    await MainActor.run {
                        self.updateResultLock.withLock {
                            guard self.resultGeneration == generation else { return }
                            completionHandler(result, result.error)
                        }
                    }
                }
            } catch is CancellationError {
                // Task was cancelled, nothing to report.
            } catch {
                if !didYieldError {
                    await MainActor.run {
                        self.updateResultLock.withLock {
                            guard self.resultGeneration == generation else { return }
                            let errorResult = self.ensureResult()
                            if errorResult.error == nil {
                                errorResult.error = QueryError.queryError(from: error)
                            }
                            completionHandler(errorResult, errorResult.error)
                        }
                    }
                }
            }
        }

        let serviceType = serviceTypeWithUniqueIdentifier()
        queryModel.setStop({ [weak self] in
            task.cancel()
            guard let self else { return }
            updateResultLock.withLock {
                // A stop retained by an older QueryModel must not cancel a new runner.
                guard self.resultGeneration == generation else { return }
                self.resultGeneration &+= 1
                self.cancelStream()
                self.result?.isStreamFinished = true
                self.result?.isLoading = false
            }
        }, serviceType: serviceType)
    }

    /// Starts a query using async stream and yields incremental results.
    open func startQueryStream(_ queryModel: QueryModel)
        -> AsyncThrowingStream<QueryResult, Error> {
        let generation = updateResultLock.withLock { resultGeneration }
        return startQueryStream(queryModel, generation: generation)
    }

    open func configurationListItems() -> Any? {
        nil
    }

    /// Cancels the current streaming request if supported.
    open func cancelStream() {}

    // MARK: - Overridable hooks

    /// Invoked when `result` is set to allow subclasses to customize side effects.
    open func resultDidUpdate(_ result: QueryResult) {}

    // MARK: - Required subclass overrides

    open func serviceType() -> ServiceType {
        fatalError("You must override \(#function) in a subclass.")
    }

    /// Returns the bundled asset name used to represent this service.
    open func iconName() -> String {
        serviceType().rawValue
    }

    open func serviceTypeWithUniqueIdentifier() -> String {
        serviceType().rawValue
    }

    open func name() -> String {
        fatalError("You must override \(#function) in a subclass.")
    }

    open func link() -> String? {
        nil
    }

    /// Word direct link. If nil, fallback to `link`.
    open func wordLink(_ queryModel: QueryModel) -> String? {
        link()
    }

    /// Translate text and return the final result.
    open func translate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> QueryResult {
        fatalError("You must override \(#function) in a subclass.")
    }

    /// Translate text and return an async stream of results.
    open func translateStream(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> AsyncThrowingStream<QueryResult, Error> {
        let generation = updateResultLock.withLock { resultGeneration }
        return AsyncThrowingStream { [weak self] continuation in
            let task = Task {
                guard let self else {
                    continuation.finish()
                    return
                }

                do {
                    try self.updateResultLock.withLock {
                        try Task.checkCancellation()
                        guard self.resultGeneration == generation else { throw CancellationError() }
                    }
                    let result = try await QueryService.$queryGeneration.withValue(generation) {
                        try await self.translate(text, from: from, to: to)
                    }
                    self.updateResultLock.withLock {
                        if self.resultGeneration == generation, !Task.isCancelled {
                            continuation.yield(result)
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
                        let errorResult = self.ensureResult()
                        if errorResult.error == nil {
                            errorResult.error = QueryError.queryError(from: error)
                        }
                        continuation.yield(errorResult)
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Optional subclass overrides

    /// Returns whether this service truncates `text` before sending a translation request.
    @nonobjc
    open func truncatesTranslationInput(_ text: String, from: TranslationLanguage) -> Bool {
        false
    }

    open func autoConvertTraditionalChinese(for result: QueryResult) -> Bool {
        false
    }

    open func serviceUsageStatus() -> ServiceUsageStatus {
        .default
    }

    open func supportedQueryType() -> QueryTextType {
        [.translation, .sentence]
    }

    open func intelligentQueryTextType() -> QueryTextType {
        [.translation, .sentence]
    }

    open func hasPrivateAPIKey() -> Bool {
        false
    }

    open func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .userProvided
    }

    open func totalFreeQueryCharacterCount() -> Int {
        100 * 10_000
    }

    open func isStream() -> Bool {
        false
    }

    open func isDuplicatable() -> Bool {
        false
    }

    open func isDeletable(_ windowType: QueryWindowType) -> Bool {
        true
    }

    /// Detect the language of the given text.
    open func detectText(_ text: String) async throws -> TranslationLanguage {
        fatalError("You must override \(#function) in a subclass.")
    }

    /// Detect the language of the given text using completion callbacks.
    open func detectText(
        _ text: String,
        completionHandler: @escaping (TranslationLanguage, Error?) -> ()
    ) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let language = try await detectText(text)
                await MainActor.run {
                    completionHandler(language, nil)
                }
            } catch {
                await MainActor.run {
                    completionHandler(.auto, error)
                }
            }
        }
    }

    /// Only TTS providers supply an audio source. The player owns fallback and cancellation.
    open func textToAudio(
        _ text: String,
        fromLanguage: TranslationLanguage,
        accent: String? = nil
    ) async throws
        -> String? {
        nil
    }

    open func supportsOCR() -> Bool { false }

    /// Whether one image request can return both the complete original and translation.
    open func supportsOCRAndTranslation() -> Bool { false }

    /// Perform OCR for the given image.
    open func ocr(
        _ image: NSImage,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> OCRResult? {
        fatalError("You must override \(#function) in a subclass.")
    }

    /// Streams image transcription deltas when supported; ordinary OCR remains a single result.
    open func ocr(
        _ image: NSImage, from: TranslationLanguage, to: TranslationLanguage,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> OCRResult? {
        try await ocr(image, from: from, to: to)
    }

    /// Perform OCR for the given query model.
    open func ocr(_ queryModel: QueryModel) async throws -> OCRResult? {
        guard let image = queryModel.ocrImage else {
            throw QueryError.error(type: .parameter, message: "Image is nil")
        }
        return try await ocr(
            image,
            from: queryModel.queryFromLanguage,
            to: queryModel.queryTargetLanguage
        )
    }

    /// Perform OCR and translation with an intermediate OCR callback.
    open func ocrAndTranslate(
        _ image: NSImage,
        from: TranslationLanguage,
        to: TranslationLanguage,
        ocrSuccess: @escaping (OCRResult, Bool) -> ()
    ) async throws
        -> (OCRResult?, QueryResult?) {
        fatalError("You must override \(#function) in a subclass.")
    }

    // MARK: Internal

    @TaskLocal static var queryGeneration: UInt?

    /// Monotonic token used to drop stale stream chunks after result reset.
    ///
    /// `resetServiceResult()` may reuse the same `QueryResult` instance, so
    /// identity checks alone cannot tell whether an async stream still belongs
    /// to the active query.
    var resultGeneration: UInt = 0

    /// Synchronizes generation checks and result changes, including terminal errors.
    /// A main-thread completion may synchronously reset the service for another query.
    let updateResultLock = NSRecursiveLock()

    /// Dictionary and free-form text services use Easydict identifiers directly.
    /// Providers with their own wire format supply a typed lookup table.
    var languageCodes: [TranslationLanguage: String] { Self.defaultLanguageCodes }

    /// Loading a service must not persist defaults or rewrite a legacy record.
    func restoreConfiguration(_ info: QueryServiceConfiguration?, windowType: QueryWindowType) {
        self.windowType = windowType
        uuid = info?.uuid ?? uuid
        enabled = info?.enabled ?? true
        storedEnabledQuery = info?.enabledQuery ?? true
    }

    /// Keep the validation request short and avoid triggering dictionary mode.
    func validate() async -> QueryResult {
        resetServiceResult()

        let text = "曾经沧海难为水"
        var latestResult = result ?? QueryResult()

        do {
            for try await result in translateStream(text, from: .simplifiedChinese, to: .english) {
                latestResult = result
            }
        } catch {
            latestResult = result ?? latestResult
            if latestResult.error == nil {
                latestResult.error = QueryError.queryError(from: error)
            }
        }

        return latestResult
    }

    // MARK: Private

    private static let defaultLanguageCodes = Dictionary(
        uniqueKeysWithValues: TranslationLanguage.allCases.map { ($0, $0.rawValue) }
    )

    private var storedEnabledQuery: Bool = true

    private var storedEnabledAutoQuery: Bool = true
}

// MARK: - QueryService Private Implementation

extension QueryService {
    /// Keeps preprocessing and stream creation in the originating query generation.
    /// The synchronous prehandle core writes shared result fields, so it uses the
    /// same lock as reset. No lock is held while awaiting stream output.
    private func startQueryStream(_ queryModel: QueryModel, generation: UInt)
        -> AsyncThrowingStream<QueryResult, Error> {
        let queryText = queryModel.queryText
        let fromLanguage = queryModel.queryFromLanguage
        let targetLanguage = queryModel.queryTargetLanguage
        return AsyncThrowingStream { [weak self] continuation in
            let task = Task {
                guard let self else {
                    continuation.finish()
                    return
                }
                var didYieldError = false
                do {
                    let stream = try self.updateResultLock.withLock { () -> AsyncThrowingStream<QueryResult, Error>? in
                        try Task.checkCancellation()
                        guard self.resultGeneration == generation else { throw CancellationError() }
                        self.queryModel = queryModel
                        let outcome = try self.prepareQuery(queryText, from: fromLanguage, to: targetLanguage)
                        if outcome.handled {
                            continuation.yield(outcome.result)
                            return nil
                        }
                        return self.translateStream(queryText, from: fromLanguage, to: targetLanguage)
                    }
                    if let stream {
                        for try await result in stream {
                            self.updateResultLock.withLock {
                                guard self.resultGeneration == generation else { return }
                                if result.error != nil { didYieldError = true }
                                continuation.yield(result)
                            }
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    self.updateResultLock.withLock {
                        guard self.resultGeneration == generation else {
                            continuation.finish()
                            return
                        }
                        if !didYieldError {
                            let errorResult = self.ensureResult()
                            if errorResult.error == nil {
                                errorResult.error = QueryError.queryError(from: error)
                            }
                            continuation.yield(errorResult)
                        }
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Builds and returns a consistent query result for prehandle checks.
    private func prepareQuery(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) throws
        -> (handled: Bool, result: QueryResult) {
        if result == nil {
            result = QueryResult()
        }

        let currentResult = result ?? QueryResult()
        result = currentResult

        currentResult.queryText = text
        currentResult.from = from
        currentResult.to = to
        currentResult.error = nil

        // Chinese conversion prehandle.
        let languages = [from, to]
        if autoConvertTraditionalChinese(for: currentResult),
           TranslationLanguage.onlyChineseVariants(languages) {
            var translatedText: String?
            if to == .simplifiedChinese {
                translatedText = text.toSimplifiedChinese()
            } else if to == .traditionalChinese {
                translatedText = text.toTraditionalChinese()
            }

            if let translatedText {
                currentResult.translatedResults = [translatedText]
                return (true, currentResult)
            }
        }

        guard languageCode(forLanguage: from) != nil, languageCode(forLanguage: to) != nil
        else {
            let error = QueryError.unsupportedLanguageError(service: self)
            currentResult.error = error
            throw error
        }

        // Free quota check for services requiring private API key.
        if apiKeyRequirement().needsUserProvidedKey,
           !hasPrivateAPIKey(),
           !QueryUsageStore.shared.hasFreeQuotaLeft(self) {
            let error = QueryError.error(
                type: .api,
                message: nil,
                errorDataMessage: NSLocalizedString("error.insufficient_quota", comment: "")
            )
            currentResult.promptURL = link()
            currentResult.error = error
            throw error
        }

        return (false, currentResult)
    }

    /// Ensure that `result` is non-nil and return it.
    private func ensureResult() -> QueryResult {
        if let result {
            return result
        }
        let newResult = QueryResult()
        result = newResult
        return newResult
    }
}
