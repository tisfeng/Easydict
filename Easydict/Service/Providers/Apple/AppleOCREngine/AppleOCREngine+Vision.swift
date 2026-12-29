//
//  AppleOCREngine+Vision.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import CoreML
import os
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
            return try await performModernVisionOCRWithFallback(
                on: cgImage,
                language: language
            )
        } else {
            logInfo("Using legacy VNRecognizeTextRequest API")
            let legacyObservations = try await performLegacyVisionOCR(
                on: cgImage, language: language
            )
            return legacyObservations.toOCRTextObservations()
        }
    }

    // MARK: Private

    /// Model initialization and the single accurate slot are shared across engines in this process.
    private static let accurateState = OSAllocatedUnfairLock(initialState: (inFlight: false, ready: false))

    private static func claimAccurateRecognition() -> Bool {
        accurateState.withLock { state in
            guard !state.inFlight else { return false }
            state.inFlight = true
            return true
        }
    }

    private static func preferredCPU(in devices: [MLComputeDevice]?) -> MLComputeDevice? {
        for case let .cpu(cpu) in devices ?? [] {
            return .cpu(cpu)
        }
        return nil
    }

    /// Checks if a given language is a valid and supported language for Vision's OCR.
    private func hasValidOCRLanguage(_ language: TranslationLanguage, isModernOCR: Bool = false) -> Bool {
        AppleLanguageMapper.shared.isSupportedOCRLanguage(language, isModernOCR: isModernOCR)
    }

    @available(macOS 26.0, *)
    private func performModernVisionOCRWithFallback(
        on cgImage: CGImage,
        language: TranslationLanguage
    ) async throws
        -> [OCRTextObservation] {
        // Snapshot the budget before waiting for the slot. Fast results cannot confirm accurate readiness.
        let timeout = Self.accurateState.withLock { $0.ready ? Duration.seconds(20) : .seconds(60) }
        logInfo("Vision OCR timeout: \(timeout)")
        let fallback = VisionOCRFallback(fastDelay: .seconds(5), timeout: timeout)
        return try await fallback.recognize { [self] level in
            if level == .fast {
                return try await performModernVisionOCR(
                    on: cgImage, language: language, recognitionLevel: .fast
                ).toOCRTextObservations()
            }

            // Only the underlying operation can release the slot, even after cancellation.
            while !Self.claimAccurateRecognition() {
                try await Task.sleep(for: .milliseconds(50))
            }
            defer { Self.accurateState.withLock { $0.inFlight = false } }
            try Task.checkCancellation()
            let observations = try await performModernVisionOCR(
                on: cgImage, language: language, recognitionLevel: .accurate
            ).toOCRTextObservations()
            try Task.checkCancellation()
            if !observations.isEmpty {
                Self.accurateState.withLock { $0.ready = true }
            }
            return observations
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

        if observations.isEmpty, language == .auto, recognitionLevel == .accurate {
            try Task.checkCancellation()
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

        let cpu = recognitionLevel == .accurate ? Self
            .preferredCPU(in: request.supportedComputeStageDevices[.main]) : nil
        if let cpu { request.setComputeDevice(cpu, for: .main) }

        logInfo(
            "Performing modern Vision OCR with language: \(language), "
                + "level: \(recognitionLevel), device: \(cpu == nil ? "automatic" : "CPU"), "
                + "auto detect: \(request.automaticallyDetectsLanguage)"
        )

        do {
            return try await request.perform(on: cgImage)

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

            // Configure Vision request
            request.recognitionLevel = .accurate
            request.recognitionLanguages = AppleLanguageMapper.shared.ocrRecognitionLanguageStrings(
                for: language
            )
            // Correction is usually useful
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = !hasValidOCRLanguage(language)

            let requestHandler = VNImageRequestHandler(cgImage: cgImage)

            // Perform request on background queue
            // Note: We use DispatchQueue instead of Task.detached to avoid potential issues
            DispatchQueue.global().async {
                // Legacy Vision can throw while listing devices. Keep its default in that case.
                let cpu = Self.preferredCPU(in: try? request.supportedComputeStageDevices[.main])
                if let cpu { request.setComputeDevice(cpu, for: .main) }
                logInfo(
                    "Performing legacy Vision OCR with language: \(language), "
                        + "device: \(cpu == nil ? "automatic" : "CPU"), auto detect: \(request.automaticallyDetectsLanguage)"
                )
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

// MARK: - VisionOCRFallback

/// Vision may ignore cancellation. Stop waiting at the deadline without joining stalled requests.
@available(macOS 26.0, *)
struct VisionOCRFallback {
    // MARK: Internal

    let fastDelay: Duration
    let timeout: Duration

    func recognize(
        using perform: @escaping @Sendable (RecognizeTextRequest.RecognitionLevel) async throws -> [OCRTextObservation]
    ) async throws
        -> [OCRTextObservation] {
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let deadline = start + timeout
        let (events, sink) = AsyncStream<Event>.makeStream()

        func attempt(_ level: RecognizeTextRequest.RecognitionLevel) -> Task<(), Never> {
            Task {
                do {
                    try Task.checkCancellation()
                    let observations = try await perform(level)
                    sink.yield(.completed(observations))
                } catch {
                    sink.yield(.failed(level, error))
                }
            }
        }

        let accurate = attempt(.accurate)
        var fast: Task<(), Never>?
        let timer = Task {
            try await Task.sleep(until: start + fastDelay, tolerance: .milliseconds(10), clock: .continuous)
            sink.yield(.startFast)
            try await Task.sleep(until: deadline, tolerance: .milliseconds(10), clock: .continuous)
            sink.finish()
        }
        defer {
            sink.finish()
            timer.cancel()
            accurate.cancel()
            fast?.cancel()
        }

        var failure: Error?
        var finished = 0
        for await event in events {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            switch event {
            case .startFast:
                break
            case let .completed(observations):
                if !observations.isEmpty { return observations }
                finished += 1
            case let .failed(level, error):
                if error is CancellationError { throw error }
                logError("Vision OCR \(level) failed: \(error.localizedDescription)")
                if level == .accurate || failure == nil { failure = error }
                finished += 1
            }

            if finished == 2 {
                if let failure { throw failure }
                throw QueryError.error(type: .noResult, message: I18nHelper.localizedString("ocr.empty_result"))
            }
            if fast == nil {
                logInfo("Starting fast Vision OCR after \(start.duration(to: .now))")
                fast = attempt(.fast)
            }
        }
        try Task.checkCancellation()
        logError("Vision OCR timed out after \(timeout)")
        throw QueryError.timeoutError
    }

    // MARK: Private

    private enum Event {
        case startFast
        case completed([OCRTextObservation])
        case failed(RecognizeTextRequest.RecognitionLevel, Error)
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
