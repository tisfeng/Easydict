//
//  AppleOCREngine+Vision.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@preconcurrency import Vision

extension AppleOCREngine {
    /// Performs text recognition using the best available API and returns unified results.
    ///
    /// This method automatically chooses between the modern RecognizeTextRequest API (macOS 26.0+)
    /// and the legacy VNRecognizeTextRequest API, then converts the results to a unified
    /// `OCRTextObservation` format for consistent processing.
    ///
    /// - Parameters:
    ///   - cgImage: The `CGImage` to perform OCR on.
    ///   - language: The preferred `Language` for recognition. Defaults to `.auto`.
    /// - Returns: Array of `OCRTextObservation` objects containing unified recognition results.
    func performVisionOCR(on cgImage: CGImage, language: TranslationLanguage = .auto) async throws
        -> [OCRTextObservation] {
        // `performModernVisionOCR` is supported on macOS 15.0+, but it seems not working in actual tests.
        // So we only use it on macOS 26.0+ for now.
        // Fix https://github.com/tisfeng/Easydict/pull/950#issuecomment-3222553146
        if #available(macOS 26.0, *) {
            logInfo("Using modern RecognizeTextRequest API")
            let modernObservations = try await performModernVisionOCRWithFallback(
                on: cgImage,
                language: language
            )
            return modernObservations.toOCRTextObservations()
        } else {
            logInfo("Using legacy VNRecognizeTextRequest API")
            let legacyObservations = try await performLegacyVisionOCR(
                on: cgImage, language: language
            )
            return legacyObservations.toOCRTextObservations()
        }
    }

    // MARK: Private

    /// Shared across engine instances so timed-out Vision work cannot accumulate in this process.
    private static let accurateRecognitionLock = NSLock()

    /// Protected by `accurateRecognitionLock` until the underlying Vision operation exits.
    private static var hasAccurateRecognitionInFlight = false

    /// Maximum time for an accurate attempt (including slot waiting) or one fast fallback.
    private var recognitionTimeout: TimeInterval { 5 }

    /// Claims the accurate slot until the underlying Vision operation exits.
    private static func claimAccurateRecognition() -> Bool {
        accurateRecognitionLock.lock()
        defer { accurateRecognitionLock.unlock() }

        guard !hasAccurateRecognitionInFlight else { return false }
        hasAccurateRecognitionInFlight = true
        return true
    }

    /// Releases the slot after Vision finishes, even if the caller has already timed out.
    private static func releaseAccurateRecognition() {
        accurateRecognitionLock.lock()
        hasAccurateRecognitionInFlight = false
        accurateRecognitionLock.unlock()
    }

    /// Checks if a given language is a valid and supported language for Vision's OCR.
    private func hasValidOCRLanguage(_ language: TranslationLanguage, isModernOCR: Bool = false) -> Bool {
        AppleLanguageMapper.shared.isSupportedOCRLanguage(language, isModernOCR: isModernOCR)
    }

    /// Gives every query a bounded accurate attempt before one fast fallback. Waiting for a busy
    /// accurate slot counts toward the deadline. The underlying operation owns the slot until it
    /// exits, even if the caller has already timed out, so stalled Vision work cannot pile up.
    @available(macOS 26.0, *)
    private func performModernVisionOCRWithFallback(
        on cgImage: CGImage,
        language: TranslationLanguage
    ) async throws
        -> [RecognizedTextObservation] {
        do {
            return try await Task.withTimeout(
                seconds: recognitionTimeout
            ) { [weak self] in
                guard let self else { throw CancellationError() }
                try Task.checkCancellation()
                while !Self.claimAccurateRecognition() {
                    // Suspend without blocking a thread; timeout cancels this wait.
                    try await Task.sleep(for: .milliseconds(50))
                }
                defer { Self.releaseAccurateRecognition() }
                try Task.checkCancellation()
                return try await performModernVisionOCR(
                    on: cgImage,
                    language: language,
                    recognitionLevel: .accurate
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            logAccurateRecognitionFallback(error: error)
        }

        do {
            return try await Task.withTimeout(
                seconds: recognitionTimeout
            ) { [weak self] in
                guard let self else { throw CancellationError() }
                return try await performModernVisionOCR(
                    on: cgImage,
                    language: language,
                    recognitionLevel: .fast
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch is TaskTimeoutError {
            logError(
                "Fast Vision OCR timed out after \(recognitionTimeout) seconds"
            )
            throw QueryError.timeoutError
        }
    }

    private func logAccurateRecognitionFallback(error: Error) {
        if error is TaskTimeoutError {
            logError(
                "Accurate Vision OCR timed out after \(recognitionTimeout) seconds; "
                    + "retrying with fast recognition"
            )
        } else {
            logError(
                "Accurate Vision OCR failed: \(error.localizedDescription); "
                    + "retrying with fast recognition"
            )
        }
    }

    // MARK: - Modern API Implementation (macOS 26.0+)

    @available(macOS 15.0, *)
    private func performModernVisionOCR(
        on cgImage: CGImage,
        language: TranslationLanguage = .auto,
        recognitionLevel: RecognizeTextRequest.RecognitionLevel
    )
        async throws
        -> [RecognizedTextObservation] {
        // Try primary OCR first
        let observations = try await performSingleModernVisionOCR(
            on: cgImage,
            language: language,
            recognitionLevel: recognitionLevel
        )

        if observations.isEmpty, language == .auto {
            // Fast recognition does not support Japanese. An empty fast result is final,
            // rather than a reason to issue a second fast request with another language.
            guard recognitionLevel == .accurate else {
                throw QueryError.error(
                    type: .noResult, message: I18nHelper.localizedString("ocr.empty_result")
                )
            }
            logInfo("No text recognized with auto language, retrying with Japanese.")
            return try await performSingleModernVisionOCR(
                on: cgImage,
                language: .japanese,
                recognitionLevel: recognitionLevel
            )
        }

        return observations
    }

    /// Performs a single Vision OCR request using the modern async API (macOS 15.0+)
    @available(macOS 15.0, *)
    private func performSingleModernVisionOCR(
        on cgImage: CGImage,
        language: TranslationLanguage = .auto,
        recognitionLevel: RecognizeTextRequest.RecognitionLevel
    )
        async throws
        -> [RecognizedTextObservation] {
        // Create the modern RecognizeTextRequest
        var request = RecognizeTextRequest()

        // Configure recognition settings
        request.recognitionLevel = recognitionLevel
        if recognitionLevel == .fast {
            // Match equivalent identifiers (for example, en and en-US) in preference order,
            // keeping Vision's supported language values rather than the app's shorthand values.
            let preferredLanguages = AppleLanguageMapper.shared.ocrRecognitionLocaleLanguages(
                for: language, isModernOCR: true
            )
            request.usesLanguageCorrection = false
            let supportedLanguages = request.supportedRecognitionLanguages
            request.recognitionLanguages = preferredLanguages.compactMap { preferredLanguage in
                supportedLanguages.first { $0.isEquivalent(to: preferredLanguage) }
            }
            let requestedLanguageIsSupported = language != .auto
                && request.recognitionLanguages.contains { $0.isEquivalent(to: language.localeLanguage) }
            request.automaticallyDetectsLanguage = !requestedLanguageIsSupported
        } else {
            request.recognitionLanguages = AppleLanguageMapper.shared.ocrRecognitionLocaleLanguages(
                for: language, isModernOCR: true
            )
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = !hasValidOCRLanguage(
                language,
                isModernOCR: true
            )
        }

        logInfo(
            "Performing modern Vision OCR with language: \(language), "
                + "level: \(recognitionLevel), "
                + "auto detect: \(request.automaticallyDetectsLanguage)"
        )

        do {
            // Perform OCR using the new async API - returns [RecognizedText]
            let recognizedTexts = try await request.perform(on: cgImage)

            if recognizedTexts.isEmpty {
                logInfo("No text recognized in the image with language: \(language)")

                // For empty results, don't throw error - let caller handle retry logic
                if language == .auto {
                    // Return empty array, caller will handle Japanese retry
                    return []
                } else {
                    // For specific language, throw error
                    let message = I18nHelper.localizedString("ocr.empty_result")
                    throw QueryError.error(type: .noResult, message: message)
                }
            }

            return recognizedTexts

        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw QueryError.queryError(from: error, type: .api)
                ?? QueryError.error(
                    type: .api, message: "Vision OCR request failed: \(error.localizedDescription)"
                )
        }
    }

    // MARK: - Legacy Vision

    /// The core async method that executes a `VNRecognizeTextRequest` on a given `CGImage`.
    ///
    /// This function configures the Vision request based on the specified language and accuracy level,
    /// and executes it asynchronously using modern Swift concurrency.
    ///
    /// - Parameters:
    ///   - cgImage: The `CGImage` to perform OCR on.
    ///   - language: The preferred `Language` for recognition. If not a valid OCR language, defaults to automatic detection.
    /// - Returns: Array of `VNRecognizedTextObservation` objects containing recognition results.
    ///
    /// - Warning: Call this function on macOS 15.0+ will crash https://github.com/tisfeng/Easydict/issues/915
    private func performLegacyVisionOCR(on cgImage: CGImage, language: TranslationLanguage = .auto)
        async throws
        -> [VNRecognizedTextObservation] {
        // Try primary OCR first
        let observations = try await performSingleLegacyVisionOCR(on: cgImage, language: language)

        /**
         Handle Japanese retry logic if needed.

         For some strange reasons, the following text cannot be recognized when using automatic language detection,
         but can be recognized when explicitly specifying Japanese.

         -----------------------------------------------------------
         ｜ アイス・スノーセーリング世界選手権大会                         ｜
         -----------------------------------------------------------
         */

        if observations.isEmpty, language == .auto {
            logInfo("No text recognized with auto language, retrying with Japanese.")
            return try await performSingleLegacyVisionOCR(on: cgImage, language: .japanese)
        }

        return observations
    }

    /// Performs a single Vision OCR request without retry logic
    private func performSingleLegacyVisionOCR(on cgImage: CGImage, language: TranslationLanguage) async throws
        -> [VNRecognizedTextObservation] {
        try await withCheckedThrowingContinuation { continuation in
            // Guard against double-resume: Vision may invoke the completion handler
            // and also throw from perform(), so only resume once.
            let continuationGate = ContinuationGate(continuation: continuation)

            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    let queryError = QueryError.queryError(from: error, type: .api)!
                    continuationGate.resume(throwing: queryError)
                    return
                }

                // Use safe cast instead of force cast: request.results can be nil
                // when Vision completes without producing observations.
                let results = (request.results as? [VNRecognizedTextObservation]) ?? []
                if results.isEmpty {
                    logInfo("No text recognized in the image with language: \(language)")

                    // For empty results, don't throw error - let caller handle retry logic
                    if language == .auto {
                        // Return empty array, caller will handle Japanese retry
                        continuationGate.resume(returning: [])
                        return
                    } else {
                        // For specific language, throw error
                        let message = I18nHelper.localizedString("ocr.empty_result")
                        let error = QueryError.error(type: .noResult, message: message)
                        continuationGate.resume(throwing: error)
                        return
                    }
                }

                continuationGate.resume(returning: results)
            }

            let enableAutoDetect = !hasValidOCRLanguage(language)
            logInfo("Performing Vision with language: \(language), auto detect: \(enableAutoDetect)")

            // Configure Vision request
            request.recognitionLevel = .accurate
            request.recognitionLanguages = AppleLanguageMapper.shared.ocrRecognitionLanguageStrings(
                for: language
            )
            // Correction is usually useful
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = enableAutoDetect

            let requestHandler = VNImageRequestHandler(cgImage: cgImage)

            // Perform request on background queue
            // Note: We use DispatchQueue instead of Task.detached to avoid potential issues
            DispatchQueue.global().async {
                do {
                    try requestHandler.perform([request])
                } catch {
                    let queryError = QueryError.queryError(from: error, type: .api)!
                    continuationGate.resume(throwing: queryError)
                }
            }
        }
    }
}

// MARK: - ContinuationGate

/// Coordinates a checked continuation so only the first completion wins.
///
/// Vision can call its completion handler and also throw from `perform()`.
/// The lock keeps that race from resuming the same continuation twice.
private final class ContinuationGate<T, E: Error>: @unchecked Sendable {
    // MARK: Lifecycle

    init(continuation: CheckedContinuation<T, E>) {
        self.continuation = continuation
    }

    // MARK: Internal

    func resume(returning value: T) {
        guard let continuation = takeContinuation() else { return }
        continuation.resume(returning: value)
    }

    func resume(throwing error: E) {
        guard let continuation = takeContinuation() else { return }
        continuation.resume(throwing: error)
    }

    // MARK: Private

    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, E>?

    /// Takes the stored continuation once, returning nil after completion.
    private func takeContinuation() -> CheckedContinuation<T, E>? {
        lock.lock()
        defer { lock.unlock() }

        let continuation = continuation
        self.continuation = nil
        return continuation
    }
}
