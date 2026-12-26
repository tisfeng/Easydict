//
//  OCRTextProcessorTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/24.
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
        #expect(input.merge(language: input.language) == input.mergedLines.joined(separator: "\n"))
    }

    @Test("English joins serial- and ization", .enabled(if: hasDictionary("en"), "Missing English dictionary"))
    func englishHyphenation() throws {
        let input = try #require(Self.cases.get()[OCRTestSample.enPaper3.imageName])
        #expect(input.merge(language: .english).contains("serialization"))
    }

    @Test("German keeps the hyphen", .enabled(if: hasDictionary("de"), "Missing German dictionary"))
    func germanHyphenation() throws {
        let input = try #require(Self.cases.get()[OCRTestSample.enPaper3.imageName])
        #expect(input.merge(language: .german).contains("serial-ization"))
    }

    // MARK: Private

    private struct MergeCase: Decodable {
        let observations: [OCRTextObservation]
        let imageSize: CGSize
        let language: TranslationLanguage
        let textAnalysis: TextAnalysis?
        let mergedLines: [String]

        func merge(language: TranslationLanguage) -> String {
            let result = OCRResult()
            result.from = language
            OCRTextProcessor().setupOCRResult(
                result,
                observations: observations,
                ocrImage: NSImage(size: imageSize),
                smartMerging: true,
                textAnalysis: textAnalysis
            )
            return result.mergedText
        }
    }

    private static let cases = Result {
        let bundle = Bundle(for: OCRTextProcessorTests.self)
        let url = try #require(bundle.url(forResource: "OCRMergeCases", withExtension: "json"))
        return try JSONDecoder().decode([String: MergeCase].self, from: Data(contentsOf: url))
    }

    private static func hasDictionary(_ code: String) -> Bool {
        NSSpellChecker.shared.availableLanguages.contains {
            Locale.Language(identifier: $0).languageCode?.identifier == code
        }
    }
}
