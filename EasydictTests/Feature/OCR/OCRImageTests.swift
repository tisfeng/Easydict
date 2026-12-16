//
//  OCRImageTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/7/7.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Foundation
import Testing

// MARK: - OCRImageTests

/// Accurate Vision requests share a single slot. Running the image cases together can
/// exhaust the timeout while waiting and inadvertently record fast recognition results.
@Suite("Apple OCR Engine Image Tests", .tags(.ocr, .integration), .serialized)
struct OCRImageTests {
    // MARK: Internal

    let ocrEngine = AppleOCREngine()

    @Test("Vision lines and smart merging", arguments: OCRTestSample.allCases)
    func recognize(_ sample: OCRTestSample) async throws {
        let expected = try sample.snapshot()
        let image = try NSImage.loadTestImage(named: sample.imageName)
        let result = try await ocrEngine.recognizeText(image: image, language: sample.language)

        // Finalization replaces result.texts with the merged lines. The original, ordered
        // Vision observations are retained in raw for the very same recognition pass.
        let observations = try #require(result.raw as? [EZRecognizedTextObservation])
        let visionLines = observations.map(\.firstText)
        #expect(visionLines == expected.visionLines, "Vision output changed for \(sample.imageName)")
        #expect(result.mergedText == expected.mergedText, "Merged text changed for \(sample.imageName)")
    }

    // MARK: - Performance Tests

    @Test(
        "OCR Performance Test",
        .tags(.ocr, .performance),
        .disabled("OCR performance test should run independently, since it may fail due to other tests interference.")
    )
    func testOCRPerformance() async throws {
        // Cost time: 1.92s
        try await measureOCRPerformance(sample: .enPaper1, language: .auto, expectedCost: 2.0)
        // Cost time: 1.32s
        try await measureOCRPerformance(sample: .enPaper1, language: .english, expectedCost: 1.5)
    }

    // MARK: Private

    // MARK: - Helper Functions

    /// Measure OCR performance for a given image with detailed timing information
    ///
    /// - Parameters:
    ///   - sample: The test sample image to process
    ///   - language: The target language for OCR recognition
    ///   - iterations: Number of iterations to run for averaging (default: 3)
    ///   - expectedCost: Expected average time for recognition in seconds
    private func measureOCRPerformance(
        sample: OCRTestSample,
        language: Language = .auto,
        iterations: Int = 1,
        expectedCost: TimeInterval
    ) async throws {
        let imageName = sample.imageName

        // Load test image
        let image = try NSImage.loadTestImage(named: imageName)

        var totalTime: TimeInterval = 0
        var results: [String] = []

        log("\n🚀 OCR Performance Test")
        log("📷 Image: \(imageName)")
        log("🌐 Language: \(language)")
        log("🔄 Iterations: \(iterations)")
        log("─────────────────────────────────")

        for i in 1 ... iterations {
            let startTime = CFAbsoluteTimeGetCurrent()

            do {
                let result = try await ocrEngine.recognizeText(
                    image: image,
                    language: language
                )
                let endTime = CFAbsoluteTimeGetCurrent()
                let executionTime = endTime - startTime

                totalTime += executionTime
                results.append(result.mergedText)

                log("📊 Iteration \(i): \(String(format: "%.3f", executionTime))s")

            } catch {
                Issue.record(
                    "OCR recognition failed in iteration \(i): \(error.localizedDescription)"
                )
                return
            }
        }

        let averageTime = totalTime / Double(iterations)
        #expect(
            averageTime < expectedCost,
            "Average time \(averageTime.string3f)s exceeds expected \(expectedCost)s"
        )

        log("─────────────────────────────────")
        log("📷 Image: \(imageName)")
        log("🌐 Language: \(language)")

        log("⏱️  Total Time: \(String(format: "%.3f", totalTime))s")
        log("📈 Average Time: \(averageTime.string3f) < \(expectedCost)s")

        log("📝 Result Preview: \(results.first?.prefix(100) ?? "No result")...")
        log("─────────────────────────────────\n")
    }
}
