//
//  OCRController.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - OCRController

/// Owns standalone recognition and combined OCR/translation for one query.
final class OCRController {
    // MARK: Lifecycle

    init(model: QueryModel, service: QueryService? = nil) {
        self.queryModel = model
        self.injectedOCRService = service
    }

    deinit {
        if let ocrConfigObserver {
            NotificationCenter.default.removeObserver(ocrConfigObserver)
        }
        ocrTask?.cancel()
        combinedOCRRequest?.cancel()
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

    /// The query model containing text and image data to be processed.
    var queryModel: QueryModel

    private(set) var combinedOCRRequest: OCRTranslationRequest?

    /// The OCR service used for text recognition (defaults to AppleService).
    var ocrService: QueryService {
        if let injectedOCRService {
            return injectedOCRService
        }
        let identifier = Defaults[.ocrServiceID]
        if let service = Self.selectedOCRService(identifier) {
            return service
        }
        return AppleService.shared
    }

    @MainActor
    var isAwaitingCombinedOCRSource: Bool {
        combinedOCRRequest?.sourceDelivered == false
    }

    @MainActor
    var isPerformingStandaloneOCR: Bool { latestOCRRequestID != nil }

    func cancelOCR() {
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
    func combinedOCRService(in services: [QueryService]) -> StreamService? {
        guard let selected = ocrService as? StreamService else { return nil }
        return services.compactMap { $0 as? StreamService }.first {
            $0.enabled && $0.enabledQuery && $0.serviceUsageStatus() != .alwaysOff
                && !$0.supportedQueryType().isEmpty && selected.canCombineOCR(with: $0)
        }
    }

    @MainActor
    func ocrAndTranslate(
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
    func ocrAndDetectText(completion: @escaping (QueryModel, Error?) -> ()) {
        ocrAndDetectText(progress: { _ in }, completion: completion)
    }

    func ocrAndDetectText(
        progress: @escaping (String) -> (), completion: @escaping (QueryModel, Error?) -> ()
    ) {
        ocrAndDetectText(using: ocrService, progress: progress, completion: completion)
    }

    /// Performs OCR on the query model's image.
    /// - Parameter completion: Callback with the OCR result and optional error.
    func ocr(completion: @escaping (OCRResult?, Error?) -> ()) {
        performOCR(using: ocrService, completion: completion)
    }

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
            requestModel.updateStreamingOCRPreviewText(streamedText)
            progress(streamedText)
            requestInput = requestModel.inputText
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
        Set(ServiceStore.shared.serviceIDsAcrossWindows())
    }

    // MARK: - Private Properties

    private let injectedOCRService: QueryService?
    private var latestOCRRequestID: UUID?
    private var ocrTask: Task<(), Never>?
    private var ocrConfigObserver: NSObjectProtocol?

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
}

extension OCRController {
    /// Asynchronously performs OCR on the query model's image.
    /// - Returns: The OCR result with recognized text.
    func ocr() async throws -> OCRResult {
        try await ocr(using: ocrService)
    }

    /// Asynchronously performs OCR on the query model's image using a specific OCR service.
    func ocr(using service: QueryService) async throws -> OCRResult {
        try await withCheckedThrowingContinuation { continuation in
            performOCR(using: service) { ocrResult, error in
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
