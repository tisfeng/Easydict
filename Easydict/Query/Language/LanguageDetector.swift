//
//  LanguageDetector.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/5.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - LanguageDetector

/// Manager for text detection and OCR functionality.
/// Coordinates multiple detection services (Apple, Google, Baidu) to provide
/// accurate language detection and optical character recognition.
public final class LanguageDetector {
    // MARK: Lifecycle

    /// Initializes a new language detector with the specified query model.
    /// - Parameter model: The query model containing text and image data.
    public init(model: QueryModel) {
        self.queryModel = model
    }

    /// Initializes a new language detector with an empty query model.
    public convenience init() {
        self.init(model: QueryModel())
        self.allowsDetachedDetection = true
    }

    deinit {
        if let ocrConfigObserver {
            NotificationCenter.default.removeObserver(ocrConfigObserver)
        }
        ocrTask?.cancel()
        combinedOCRRequest?.cancel()
    }

    // MARK: Public

    /// The query model containing text and image data to be processed.
    public var queryModel: QueryModel

    /// The OCR service used for text recognition (defaults to AppleService).
    public var ocrService: QueryService {
        let identifier = Defaults[.ocrServiceID]
        if let service = Self.selectedOCRService(identifier) {
            return service
        }
        return AppleService.shared
    }

    // MARK: - Public Methods

    @MainActor
    public var isAwaitingCombinedOCRSource: Bool {
        combinedOCRRequest?.sourceDelivered == false
    }

    public func cancelOCR() {
        if let ocrConfigObserver {
            NotificationCenter.default.removeObserver(ocrConfigObserver)
            self.ocrConfigObserver = nil
        }
        combinedOCRRequest?.cancel()
        combinedOCRRequest = nil
        latestOCRRequestID = nil
        ocrTask?.cancel()
        ocrTask = nil
    }

    /// Returns an enabled translator backed by the same configured image service.
    @MainActor
    public func combinedOCRService(in services: [QueryService]) -> StreamService? {
        guard let selected = ocrService as? StreamService else { return nil }
        return services.compactMap { $0 as? StreamService }.first {
            $0.enabled && $0.enabledQuery && $0.serviceUsageStatus() != .alwaysOff
                && !$0.supportedQueryType().isEmpty && selected.canCombineOCR(with: $0)
        }
    }

    @MainActor
    public func ocrAndTranslate(
        using service: StreamService, progress: @escaping (String) -> (),
        ocrCompletion: @escaping (QueryModel, Error?) -> (),
        stateUpdate: @escaping (QueryResult) -> () = { _ in },
        translation: @escaping (QueryResult, Error?) -> ()
    ) {
        cancelOCR()
        let model = queryModel
        service.queryModel = model
        let identifier = UUID()
        let request = OCRTranslationRequest(
            identifier: identifier, model: model, service: service,
            isCurrent: { [weak self, weak model] in
                self?.queryModel === model && self?.combinedOCRRequest?.identifier == identifier
            }, sourceProgress: progress, sourceCompletion: ocrCompletion, translation: translation,
            stateUpdate: stateUpdate,
            finished: { [weak self] in
                // A replacement can install a new request before the cancelled task unwinds.
                if self?.combinedOCRRequest?.identifier == identifier {
                    self?.combinedOCRRequest = nil
                }
            }
        )
        combinedOCRRequest = request
        request.start()
    }

    /// Performs OCR on the query model's image and then detects the language of the OCR result.
    /// - Parameter completion: Callback with the updated query model and optional error.
    public func ocrAndDetectText(completion: @escaping (QueryModel, Error?) -> ()) {
        ocrAndDetectText(progress: { _ in }, completion: completion)
    }

    public func ocrAndDetectText(
        progress: @escaping (String) -> (), completion: @escaping (QueryModel, Error?) -> ()
    ) {
        ocrAndDetectText(using: ocrService, progress: progress, completion: completion)
    }

    /// Detects the language of the given text using Apple, Google, and/or Baidu services
    /// based on the configured language detection optimization setting.
    /// - Parameters:
    ///   - queryText: The text to detect the language of.
    ///   - completion: Callback with the updated query model and optional error.
    public func detectText(_ queryText: String, completion: @escaping (QueryModel, Error?) -> ()) {
        guard !queryText.isEmpty else {
            let errorMessage = "detectText cannot be nil"
            logError(errorMessage)
            completion(queryModel, QueryError.error(type: .parameter, message: errorMessage))
            return
        }

        appleService.detectText(queryText) { [weak self] appleDetectedLanguage, error in
            guard let self else {
                completion(QueryModel(), error)
                return
            }
            guard canApplyDetectedLanguage(for: queryText) else {
                completion(queryModel, staleDetectionError())
                return
            }

            var preferredLanguages = LanguagePreferences.preferred

            // Add English and Chinese to the preferred language list.
            // System detect for English and Chinese is relatively accurate,
            // so we don't need to use Google or Baidu to detect again.
            preferredLanguages.append(contentsOf: [
                .english,
                .simplifiedChinese,
                .traditionalChinese,
            ])

            let isPreferredLanguage = preferredLanguages.contains(appleDetectedLanguage)

            let languageDetectOptimize = AppConfiguration.shared.languageDetectOptimize

            // If the detected language is preferred or optimization is disabled, use Apple's result.
            if isPreferredLanguage || languageDetectOptimize == .none {
                handleDetectedLanguage(
                    appleDetectedLanguage,
                    queryText: queryText,
                    error: error,
                    completion: completion
                )
                return
            }

            // Otherwise, use configured optimization service (Baidu or Google).
            if languageDetectOptimize == .baidu {
                baiduDetect(
                    queryText: queryText,
                    fallbackLanguage: appleDetectedLanguage,
                    fallbackError: error,
                    completion: completion
                )
                return
            }

            if languageDetectOptimize == .google {
                googleDetect(
                    queryText: queryText,
                    fallbackLanguage: appleDetectedLanguage,
                    fallbackError: error,
                    completion: completion
                )
                return
            }
        }
    }

    /// Performs OCR on the query model's image.
    /// - Parameter completion: Callback with the OCR result and optional error.
    public func ocr(completion: @escaping (OCRResult?, Error?) -> ()) {
        performOCR(using: ocrService, completion: completion)
    }

    // MARK: Internal

    struct OCRServiceOption: Identifiable {
        let id: String
        let title: String
        let enabled: Bool
        let sendsImages: Bool
    }

    static var ocrServiceOptions: [OCRServiceOption] {
        let apple = OCRServiceOption(
            id: ServiceType.apple.rawValue, title: AppleService.shared.name(), enabled: true, sendsImages: false
        )
        let ids = configuredServiceIDs
        let numbers = Defaults[.customOpenAINameNumbers]
        let orderedIDs = ids.sorted { lhs, rhs in
            let left = ServiceIdentifier(lhs)
            let right = ServiceIdentifier(rhs)
            guard left.serviceType == .customOpenAI, right.serviceType == .customOpenAI else { return lhs < rhs }
            return (numbers[left.uuid] ?? Int.max, lhs) < (numbers[right.uuid] ?? Int.max, rhs)
        }
        return [apple] + orderedIDs.compactMap { identifier in
            guard let service = makeOCRService(identifier) else { return nil }
            let stream = service as? StreamService
            let host = stream.flatMap { URL(string: $0.endpoint)?.host?.lowercased() }
            let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host ?? "")
            return OCRServiceOption(
                id: identifier, title: service.name(), enabled: stream?.acceptsOCRImages ?? true,
                sendsImages: !local
            )
        }
    }

    var combinedOCRRequest: OCRTranslationRequest?

    @MainActor
    var isPerformingStandaloneOCR: Bool { latestOCRRequestID != nil }

    func ocrAndDetectText(
        using service: QueryService, progress: @escaping (String) -> (),
        completion: @escaping (QueryModel, Error?) -> ()
    ) {
        cancelOCR()
        let requestModel = queryModel
        let requestImage = requestModel.ocrImage
        let requestAction = requestModel.actionType
        var requestInput = requestModel.inputText
        var streamedText = ""
        var lastProgressTime = Date.distantPast
        let requestLanguage = requestModel.queryFromLanguage
        let requestConfig = (service as? StreamService)?.ocrTranslationConfiguration
        let requestID = UUID()
        latestOCRRequestID = requestID
        ocrTask = performOCR(using: service, onDelta: { [weak self] delta in
            guard let self, latestOCRRequestID == requestID,
                  (service as? StreamService)?.ocrTranslationConfiguration == requestConfig,
                  queryModel === requestModel, requestModel.ocrImage === requestImage,
                  requestModel.actionType == requestAction,
                  requestModel.inputText == requestInput,
                  requestModel.queryFromLanguage == requestLanguage else { return }
            streamedText += delta
            guard !streamedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Date().timeIntervalSince(lastProgressTime) >= 0.08 else { return }
            lastProgressTime = Date()
            requestInput = streamedText
            requestModel.inputText = streamedText
            progress(streamedText)
        }) { [weak self] ocrResult, error in
            guard let self else {
                return
            }

            guard latestOCRRequestID == requestID else { return }
            if let ocrConfigObserver {
                NotificationCenter.default.removeObserver(ocrConfigObserver)
                self.ocrConfigObserver = nil
            }
            ocrTask = nil
            latestOCRRequestID = nil

            // A superseded OCR request must not replace a newer screenshot preview.
            guard queryModel === requestModel,
                  requestModel.ocrImage === requestImage, requestModel.actionType == requestAction,
                  requestModel.inputText == requestInput else { return }

            // Another window or settings edit can change language or model without starting a new request here.
            guard requestModel.queryFromLanguage == requestLanguage,
                  (service as? StreamService)?.ocrTranslationConfiguration == requestConfig
            else {
                completion(requestModel, CocoaError(.userCancelled))
                return
            }

            if error is CancellationError {
                completion(requestModel, CocoaError(.userCancelled))
                return
            }

            guard let ocrResult else {
                completion(queryModel, error)
                return
            }

            queryModel.inputText = ocrResult.mergedText
            let ocrLanguage = ocrResult.from
            if ocrLanguage != .auto {
                queryModel.detectedLanguage = ocrLanguage
                if service is StreamService {
                    queryModel.needDetectLanguage = false
                }
            }

            completion(queryModel, error)
        }
        if ocrTask != nil, let streamService = service as? StreamService {
            ocrConfigObserver = NotificationCenter.default.addObserver(
                forName: .serviceHasUpdated,
                object: nil,
                queue: .main
            ) { [weak self, weak streamService] _ in
                guard let self,
                      let streamService,
                      latestOCRRequestID == requestID,
                      streamService.ocrTranslationConfiguration != requestConfig
                else { return }
                cancelOCR()
                completion(requestModel, CocoaError(.userCancelled))
            }
        }
    }

    // MARK: Private

    private static var configuredServiceIDs: Set<String> {
        let storage = LocalStorage.shared()
        return Set([QueryWindowType.fixed, .main, .mini].flatMap { storage.allServiceTypes($0) })
    }

    // MARK: - Private Properties

    private var latestOCRRequestID: UUID?
    private var ocrTask: Task<(), Never>?
    private var ocrConfigObserver: NSObjectProtocol?

    private var allowsDetachedDetection = false

    private lazy var appleService: AppleService = .shared

    private lazy var googleService: GoogleService = .init()

    private lazy var baiduService: BaiduService = .init()

    private static func makeOCRService(_ identifier: String) -> QueryService? {
        guard identifier != ServiceType.apple.rawValue,
              let service = QueryServiceFactory.shared.service(withTypeId: identifier),
              service.supportsOCR() else { return nil }
        return service
    }

    private static func selectedOCRService(_ identifier: String) -> QueryService? {
        guard identifier != ServiceType.apple.rawValue, configuredServiceIDs.contains(identifier) else { return nil }
        return makeOCRService(identifier)
    }

    @discardableResult
    private func performOCR(
        using service: QueryService, onDelta: @escaping (String) -> () = { _ in },
        completion: @escaping (OCRResult?, Error?) -> ()
    )
        -> Task<(), Never>? {
        guard let image = queryModel.ocrImage else {
            let error = QueryError.error(type: .parameter, message: "ocr image cannot be nil")
            completion(nil, error)
            return nil
        }

        let sourceLanguage = queryModel.queryFromLanguage
        let targetLanguage = queryModel.queryTargetLanguage
        return Task {
            let (deltas, continuation) = AsyncStream<String>.makeStream()
            // Consume on the main actor and drain before completion, preserving provider order.
            let progressTask = Task { @MainActor in
                for await delta in deltas { onDelta(delta) }
            }
            do {
                let result = try await service.ocr(image, from: sourceLanguage, to: targetLanguage, onDelta: {
                    continuation.yield($0)
                })
                continuation.finish()
                await progressTask.value
                try Task.checkCancellation()
                await MainActor.run {
                    completion(result, nil)
                }
            } catch {
                continuation.finish()
                await progressTask.value
                await MainActor.run {
                    completion(nil, error)
                }
            }
        }
    }

    // MARK: - Private Methods

    private func canApplyDetectedLanguage(for queryText: String) -> Bool {
        allowsDetachedDetection || queryModel.queryText == queryText
    }

    private func staleDetectionError() -> QueryError {
        QueryError.error(type: .parameter, message: "Stale language detection result")
    }

    /// Handles the detected language by updating the query model and calling the completion handler.
    /// - Parameters:
    ///   - language: The detected language.
    ///   - error: Optional error from detection.
    ///   - completion: Callback to invoke with the updated query model and error.
    private func handleDetectedLanguage(
        _ language: TranslationLanguage,
        queryText: String,
        error: Error?,
        completion: @escaping (QueryModel, Error?) -> ()
    ) {
        guard canApplyDetectedLanguage(for: queryText) else {
            completion(queryModel, staleDetectionError())
            return
        }
        queryModel.detectedLanguage = language

        // If detection succeeded, we don't need to detect again temporarily.
        queryModel.needDetectLanguage = (error != nil)

        completion(queryModel, error)
    }

    /// Detects language using Baidu's service as a fallback.
    /// - Parameters:
    ///   - queryText: The text to detect.
    ///   - fallbackLanguage: The language to use if Baidu detection fails.
    ///   - fallbackError: The error from the previous detection attempt.
    ///   - completion: Callback to invoke with the updated query model and error.
    private func baiduDetect(
        queryText: String,
        fallbackLanguage: TranslationLanguage,
        fallbackError: Error?,
        completion: @escaping (QueryModel, Error?) -> ()
    ) {
        baiduService.detectText(queryText) { [weak self] language, error in
            guard let self else {
                completion(QueryModel(), error)
                return
            }

            let detectedLanguage = error == nil ? language : fallbackLanguage

            if error == nil {
                logInfo("Baidu detected: \(language)")
            } else {
                logError("Baidu detect error: \(error?.localizedDescription ?? "unknown")")
            }

            handleDetectedLanguage(
                detectedLanguage,
                queryText: queryText,
                error: error ?? fallbackError,
                completion: completion
            )
        }
    }

    /// Detects language using Google's service as a primary fallback,
    /// then Baidu's service if Google fails.
    /// - Parameters:
    ///   - queryText: The text to detect.
    ///   - fallbackLanguage: The language to use if all detection attempts fail.
    ///   - fallbackError: The error from the previous detection attempt.
    ///   - completion: Callback to invoke with the updated query model and error.
    private func googleDetect(
        queryText: String,
        fallbackLanguage: TranslationLanguage,
        fallbackError: Error?,
        completion: @escaping (QueryModel, Error?) -> ()
    ) {
        googleService.detectText(queryText) { [weak self] language, error in
            guard let self else {
                completion(QueryModel(), error)
                return
            }

            if error == nil {
                logInfo("Google detected: \(language)")
                handleDetectedLanguage(
                    language,
                    queryText: queryText,
                    error: nil,
                    completion: completion
                )
                return
            }

            logError("Google detect error: \(error?.localizedDescription ?? "unknown")")

            // If Google detection failed, use Baidu detection.
            baiduDetect(
                queryText: queryText,
                fallbackLanguage: fallbackLanguage,
                fallbackError: fallbackError,
                completion: completion
            )
        }
    }
}

// MARK: - LanguageDetector + Async

extension LanguageDetector {
    /// Asynchronously detects the language of the given text.
    /// - Parameter text: The text to detect language of.
    /// - Returns: The query model with detected language set.
    public func detectText(_ text: String) async throws -> QueryModel {
        try await withCheckedThrowingContinuation { continuation in
            detectText(text) { queryModel, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: queryModel)
                }
            }
        }
    }

    /// Asynchronously performs OCR on the query model's image.
    /// - Returns: The OCR result with recognized text.
    public func ocr() async throws -> OCRResult {
        try await withCheckedThrowingContinuation { continuation in
            ocr { ocrResult, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let ocrResult {
                    continuation.resume(returning: ocrResult)
                } else {
                    continuation.resume(throwing: QueryError.error(type: .api, message: "OCR failed"))
                }
            }
        }
    }
}
