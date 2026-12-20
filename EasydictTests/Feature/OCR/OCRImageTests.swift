//
//  OCRImageTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/7/7.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Testing

// MARK: - OCRImageTests

/// Accurate Vision requests share a single slot. Running the image cases together can
/// exhaust the timeout while waiting and inadvertently record fast recognition results.
@Suite("Apple OCR Engine Image Tests", .tags(.ocr, .integration), .serialized)
struct OCRImageTests {
    let ocrEngine = AppleOCREngine()

    @Test("Vision lines and smart merging", arguments: OCRTestSample.allCases)
    func recognize(_ sample: OCRTestSample) async throws {
        let expected = try sample.snapshot()
        let image = try NSImage.loadTestImage(named: sample.imageName)
        let result = try await ocrEngine.recognizeText(image: image, language: sample.language)

        // Finalization replaces result.texts with the merged lines. The original, ordered
        // Vision observations are retained in raw for the very same recognition pass.
        let observations = try #require(result.raw as? [OCRTextObservation])
        let visionLines = observations.map(\.firstText)
        #expect(visionLines == expected.visionLines, "Vision output changed for \(sample.imageName)")
        #expect(result.mergedText == expected.mergedText, "Merged text changed for \(sample.imageName)")
    }
}
