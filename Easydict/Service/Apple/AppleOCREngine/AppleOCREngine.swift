//
//  AppleOCREngine.swift
//  Easydict
//
//  Created by tisfeng on 2025/6/21.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import CoreImage
import Foundation
import NaturalLanguage

// MARK: - AppleOCREngine

/// A wrapper around Apple's Vision framework to provide OCR (Optical Character Recognition) services.
///
/// This class simplifies the process of recognizing text from an image by encapsulating the setup
/// and execution of `VNRecognizeTextRequest`. It coordinates the entire OCR pipeline, from handling
/// the initial image to delegating the final text processing to `OCRTextProcessor`.
///
/// It supports both a traditional callback-based API and a modern async/await interface.
public class AppleOCREngine {
    // MARK: Internal

    /// Performs text recognition on a given image using async/await.
    ///
    /// This method orchestrates a one-pass or two-pass OCR process:
    /// 1.  **First Pass**: Performs an initial recognition. If the language is set to `.auto`,
    ///     this pass also serves to detect the document's language.
    /// 2.  **Second Pass (Optional)**: If text is short and language is auto, runs multi-language
    ///     candidate selection for improved accuracy.
    ///
    /// - Parameters:
    ///   - image: The `NSImage` to recognize text from.
    ///   - language: The preferred `Language` for recognition. Defaults to `.auto`.
    ///   - requiresAccurateRecognition: Whether to perform a second-pass OCR for accurate recognition.
    ///     **⚠️ Important**: When enabled, this may significantly increase processing time as it runs
    ///     multi-language OCR concurrently to select the most accurate result. Only enable when
    ///     high accuracy is required. Defaults to `false`.
    /// - Returns: An `OCRResult` containing the recognized and processed text.
    func recognizeText(
        image: NSImage,
        language: TranslationLanguage = .auto,
        requiresAccurateRecognition: Bool = false
    ) async throws
        -> OCRResult {
        try await recognizeText(
            image: image,
            language: language,
            requiresAccurateRecognition: requiresAccurateRecognition,
            detectsQRCodes: true
        )
    }

    func pasteboardOCR() {
        logInfo("Pasteboard OCR")
        if let image = NSPasteboard.general.image {
            Task {
                do {
                    try await showOCRWindow(image: image)
                } catch {
                    logError("Pasteboard OCR failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func showOCRWindow(image: NSImage, language: TranslationLanguage = .auto) async throws {
        let result = try await recognizeText(image: image, language: language)
        let mergedText = result.mergedText

        Task { @MainActor in
            OCRWindowManager.shared.showWindow(
                image: image,
                bands: textProcessor.bands,
                mergedText: mergedText
            )
        }
    }

    /// Callback-based text recognition api
    func recognizeText(
        image: NSImage,
        language: TranslationLanguage = .auto,
        completion: @escaping (OCRResult?, Error?) -> ()
    ) {
        Task {
            do {
                let result = try await recognizeText(image: image, language: language)
                await MainActor.run {
                    completion(result, nil)
                }
            } catch {
                await MainActor.run {
                    completion(nil, error)
                }
            }
        }
    }

    // MARK: Private

    /// Sorts and merges the recognized text observations.
    private let textProcessor = OCRTextProcessor()

    /// Handles QR code detection and OCR content integration.
    private let qrCode = QRCode()

    /// A mapper to convert between Easydict's `Language` enum and Apple's language identifiers.
    private let languageMapper = AppleLanguageMapper.shared

    /// Language detector used for tie-breaking when confidences are equal.
    private let languageDetector = AppleLanguageDetector()

    /// Runs OCR while allowing internal retries to skip duplicate QR code detection.
    private func recognizeText(
        image: NSImage,
        language: TranslationLanguage,
        requiresAccurateRecognition: Bool,
        detectsQRCodes: Bool
    ) async throws
        -> OCRResult {
        try Task.checkCancellation()
        logInfo("Recognizing text in image with language: \(language), image size: \(image.size)")

        guard image.isValid else {
            throw QueryError.error(type: .parameter, message: "Invalid image provided for OCR")
        }

        // Convert NSImage to CGImage
        guard let cgImage = image.toCGImage() else {
            throw QueryError.error(
                type: .parameter, message: "Failed to convert NSImage to CGImage"
            )
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let qrCodePayloads = detectsQRCodes ? try await qrCode.payloads(in: cgImage) : []

        // Perform Vision OCR using unified API
        let observations: [OCRTextObservation]
        do {
            observations = try await performVisionOCR(on: cgImage, language: language)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard !qrCodePayloads.isEmpty else { throw error }

            logError(
                "Text recognition failed; using QR code payloads: \(error.localizedDescription)"
            )
            textProcessor.reset()
            return qrCode.makeResult(payloads: qrCodePayloads, language: language)
        }

        try Task.checkCancellation()
        logInfo("Recognize observations count: \(observations.count) (\(language))")
        logInfo("Cost time: \(startTime.elapsedTimeString) seconds")

        let ocrResult = OCRResult()
        ocrResult.from = language

        let mergedText = observations.simpleMergedText
        let detectedLanguage = languageDetector.detectLanguage(text: mergedText)
        let rawProbabilities = languageDetector.rawProbabilities
        let textAnalysis = languageDetector.getTextAnalysis()
        logInfo(
            "Detected language: \(detectedLanguage), probabilities: \(rawProbabilities.prettyPrinted)"
        )

        // If OCR text is long enough, consider its detected language confident.
        // If text is too short, we need to recognize it with all candidate languages.
        let hasEnoughLength = mergedText.count > 50
        let hasDesignatedLanguage = language != .auto

        let smartMerging = hasDesignatedLanguage
            || hasEnoughLength
            || hasDominantLanguage(in: rawProbabilities)
            || rawProbabilities.isEmpty

        logInfo("Merged text char count: \(mergedText.count)")
        logInfo("Performing OCR text processing, smart merging: \(smartMerging)")

        textProcessor.setupOCRResult(
            ocrResult,
            observations: observations,
            ocrImage: image,
            smartMerging: smartMerging,
            textAnalysis: textAnalysis
        )

        if language == .auto {
            ocrResult.from = detectedLanguage
        }

        // Determine whether to perform second-pass OCR:
        // 1. If requiresAccurateRecognition is false, skip second pass regardless of smartMerging
        // 2. If requiresAccurateRecognition is true but smartMerging is true, still skip second pass
        //    (we're already confident enough with the result)
        // 3. Only perform second pass when requiresAccurateRecognition is true AND smartMerging is false

        try Task.checkCancellation()
        if !requiresAccurateRecognition || smartMerging {
            qrCode.append(qrCodePayloads, to: ocrResult)
            logInfo("OCR completion (\(language)) cost time: \(startTime.elapsedTimeString) seconds")
            return ocrResult
        }

        // If we reach here, we need to run OCR for multiple candidate languages.

        let startSelectTime = CFAbsoluteTimeGetCurrent()

        let mostConfidentResult = try await selectBestOCRResult(
            from: image,
            candidates: rawProbabilities
        )

        try Task.checkCancellation()
        qrCode.append(qrCodePayloads, to: mostConfidentResult)

        logInfo("Get most confident OCR cost time: \(startSelectTime.elapsedTimeString) seconds")
        logInfo("Total OCR cost time: \(startTime.elapsedTimeString) seconds")

        return mostConfidentResult
    }

    /// Performs multi-language OCR and selects the best result using trusted candidate filtering.
    /// - Parameters:
    ///   - image: Source image for OCR
    ///   - languageProbabilities: Candidate languages with detection probabilities
    /// - Returns: Best OCR result based on language consistency and confidence
    private func selectBestOCRResult(
        from image: NSImage,
        candidates languageProbabilities: [NLLanguage: Double]
    ) async throws
        -> OCRResult {
        logInfo("Selecting best OCR from candidates: \(languageProbabilities.prettyPrinted)")

        // Run concurrent OCR for all candidates
        let results = try await performConcurrentOCR(
            image: image, candidates: languageProbabilities
        )

        // Filter trusted results and select best
        return selectTrustedResult(from: results)
    }

    /// Runs OCR concurrently for all candidate languages
    private func performConcurrentOCR(image: NSImage, candidates: [NLLanguage: Double]) async throws
        -> [OCRResult] {
        let sortedLanguages = candidates.sorted { $0.value > $1.value }.map { $0.key }
        /**
         We don't nedd ChildTaskResult type annotation anymore with Swift 6.1+
         But we still keep it for compatibility with older Swift versions for now.
         We can remove it when we drop support for older Swift versions.

         Refer: https://github.com/swiftlang/swift-evolution/blob/main/proposals/0442-allow-taskgroup-childtaskresult-type-to-be-inferred.md

         The same as `Trailing Comma in Function Call Argument Lists` proposal:
         https://github.com/swiftlang/swift-evolution/blob/main/proposals/0439-trailing-comma-lists.md
         */
        let results = await withTaskGroup(of: OCRResult?.self) { group in
            for nlLanguage in sortedLanguages {
                let language = languageMapper.languageEnum(from: nlLanguage)
                guard language != .auto else { continue }

                group.addTask { [weak self] in
                    try? await self?.recognizeText(
                        image: image,
                        language: language,
                        requiresAccurateRecognition: false,
                        detectsQRCodes: false
                    )
                }
            }

            var collected: [OCRResult] = []
            for await result in group {
                if let result {
                    collected.append(result)
                }
            }
            return collected
        }

        guard !results.isEmpty else {
            throw QueryError.error(
                type: .noResult, message: I18nHelper.localizedString("ocr_result_is_empty")
            )
        }

        return results
    }

    /// Selects the best result using trusted candidate filtering
    private func selectTrustedResult(from results: [OCRResult]) -> OCRResult {
        // Build trusted results (language detection matches OCR language)
        let trusted = results.compactMap { candidate -> OCRResult? in
            let detected = languageDetector.detectLanguage(text: candidate.mergedText)
            guard detected == candidate.from else { return nil }

            // Boost confidence for high language detection confidence
            let nlLanguage = languageMapper.appleLanguagesDictionary[detected] ?? .undetermined
            let languageConfidence = languageDetector.rawProbabilities[nlLanguage] ?? 0.0

            if languageConfidence >= 0.9 {
                candidate.confidence += languageConfidence
            }

            return candidate
        }

        // Return best trusted result, or fallback to highest confidence
        let candidates = trusted.isEmpty ? results : trusted
        guard let best = candidates.max(by: { $0.confidence < $1.confidence }) else {
            // Should not happen since results is guaranteed non-empty by caller,
            // but guard against unexpected edge cases to avoid a crash.
            return results[0]
        }
        return best
    }

    /// Determines if there is a dominant language in the raw probabilities.
    ///
    /// A language is considered dominant if:
    /// 1. Its probability is greater than 0.95
    /// 2. The difference between the highest and second highest probability is greater than 0.9
    ///
    /// - Parameter rawProbabilities: Dictionary of language probabilities from language detection
    /// - Returns: True if there is a dominant language, false otherwise
    private func hasDominantLanguage(in rawProbabilities: [NLLanguage: Double]) -> Bool {
        let minDominantProbability = 0.95
        let minProbabilityGap = 0.9

        guard rawProbabilities.count >= 2 else {
            // If there's only one language or none, check if it's above the dominant threshold
            return rawProbabilities.values.first ?? 0 > minDominantProbability
        }

        // Sort probabilities in descending order
        let sortedProbabilities = rawProbabilities.values.sorted(by: >)

        let highest = sortedProbabilities[0]
        let secondHighest = sortedProbabilities[1]

        // Check both conditions for dominant language
        let hasDominant =
            highest > minDominantProbability && (highest - secondHighest) > minProbabilityGap
        logInfo(
            "Has dominant language: \(hasDominant), highest: \(highest.string2f), second highest: \(secondHighest.string2f)"
        )

        return hasDominant
    }
}
