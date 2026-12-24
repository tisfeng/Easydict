//
//  OCRTextProcessorTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Testing

/// Replay the first Vision candidate and its original geometry without recognizing the image again.
/// Keep the expected paragraphs independent of updates to the live Vision snapshots.
@Suite("OCR paragraph merging", .tags(.ocr, .unit))
final class OCRTextProcessorTests {
    // MARK: Internal

    @Test("Merge recorded lines in reading order", arguments: [
        OCRTestSample.enText3, .enPaper3, .enTextTwoColumns2, .enTextList1, .enTextLetter338,
        .zhText2, .zhTextList1, .zhPoetry1, .zhClassicalPoetry2, .zhClassicalLyrics1, .zhTextBitcoin, .enPoetry8,
    ])
    func merge(_ sample: OCRTestSample) throws {
        let cases = try Self.cases.get()
        let input = try #require(cases[sample.imageName], "Missing merge case for \(sample.imageName)")
        let result = OCRResult()
        result.from = input.language
        OCRTextProcessor().setupOCRResult(
            result,
            observations: input.observations,
            ocrImage: NSImage(size: input.imageSize),
            smartMerging: true,
            textAnalysis: input.textAnalysis
        )
        #expect(result.mergedText == input.mergedLines.joined(separator: "\n"))
    }

    // MARK: Private

    private struct MergeCase: Decodable {
        let observations: [OCRTextObservation]
        let imageSize: CGSize
        let language: TranslationLanguage
        let textAnalysis: TextAnalysis?
        let mergedLines: [String]
    }

    private static let cases = Result {
        let bundle = Bundle(for: OCRTextProcessorTests.self)
        let url = try #require(bundle.url(forResource: "OCRMergeCases", withExtension: "json"))
        return try JSONDecoder().decode([String: MergeCase].self, from: Data(contentsOf: url))
    }
}
