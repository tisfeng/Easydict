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

/// Serialize image requests so they do not compete for the accurate Vision slot.
@Suite("Apple OCR Engine Image Tests", .tags(.ocr, .integration), .serialized)
struct OCRImageTests {
    // MARK: Internal

    @Test("Vision and merging return text", arguments: OCRTestSample.allCases)
    func recognize(_ sample: OCRTestSample) async throws {
        _ = try await visionText(for: sample)
    }

    @Test("Report Vision character error rate against transcriptions")
    func reportCharacterErrorRate() async throws {
        let bundle = Bundle(for: BundleLocator.self)
        let url = try #require(bundle.url(forResource: "OCRReferenceTexts", withExtension: "json"))
        let references = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        try #require(!references.isEmpty)
        var totalEdits = 0
        var totalCharacters = 0
        for (name, reference) in references.sorted(by: { $0.key < $1.key }) {
            let sample = try #require(OCRTestSample(rawValue: name))
            let expected = normalized(reference)
            try #require(!expected.isEmpty, "Empty transcription for \(name)")
            let actual = try await visionText(for: sample)
            let edits = editDistance(expected, normalized(actual))
            totalEdits += edits
            totalCharacters += expected.count
            print("Vision CER \(name): \(edits)/\(expected.count)")
        }
        let rate = Double(totalEdits) / Double(totalCharacters)
        print(
            "Vision CER total: \(totalEdits)/\(totalCharacters) (\(rate.formatted(.percent.precision(.fractionLength(2)))))"
        )
    }

    // MARK: Private

    private final class BundleLocator {}

    private let ocrEngine = AppleOCREngine()

    private func visionText(for sample: OCRTestSample) async throws -> String {
        let image = try NSImage.loadTestImage(named: sample.imageName)
        let result = try await ocrEngine.recognizeText(image: image, language: sample.language)
        let observations = try #require(result.raw as? [OCRTextObservation])
        let text = observations.map(\.firstText).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!text.isEmpty, "Empty Vision output for \(sample.imageName)")
        let merged = result.mergedText.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!merged.isEmpty, "Empty merged text for \(sample.imageName)")
        return text
    }

    private func normalized(_ text: String) -> [Character] {
        Array(text.precomposedStringWithCompatibilityMapping.filter { !$0.isWhitespace })
    }

    /// Levenshtein distance with unit costs for character insertions, deletions and substitutions.
    private func editDistance(_ expected: [Character], _ actual: [Character]) -> Int {
        var previous = Array(0 ... expected.count)
        for (i, character) in actual.enumerated() {
            var row = [i + 1]
            for (j, target) in expected.enumerated() {
                let substitution = previous[j] + (character == target ? 0 : 1)
                row.append(min(row[j] + 1, previous[j + 1] + 1, substitution))
            }
            previous = row
        }
        return previous[expected.count]
    }
}
