//
//  OCRTextProcessingTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

// MARK: - OCRTextProcessingTests

/// Tests for OCR text processing and normalization
@Suite("OCR Processing English Text", .tags(.ocr, .unit))
struct OCRTextProcessingTests {
    let normalizer = OCRTextNormalizer(metrics: OCRSection(language: .english))

    @Test("Preserves version ellipsis and normalizes spacing and decimals")
    func spacingAndEllipsisPreservation() {
        #expect(normalizer.normalizeText("Full Changelog: 2.13.0...2.14.1").contains("2.13.0...2.14.1"))

        let normalized = normalizer
            .normalizeText("Hello    world   test\nHello , world .Test ; again !\nThe price is 10.99 dollars")
        for expected in ["Hello world test", "Hello, world. Test; again!", "10.99"] {
            #expect(normalized.contains(expected))
        }
        #expect(!normalized.contains("    "))
    }

    @Test("Essential OCR symbol corrections")
    func testEssentialSymbolCorrections() {
        let input = "don´t work properly\nhello—world connection\npages 1–10 range\n"
            + "test―case scenario\nwait… for response\nItem 1 • Item 2 ⋅ Item 3 ∙ Item 4"
        let normalized = normalizer.normalizeText(input)
        for expected in [
            "don't work",
            "hello-world",
            "pages 1-10",
            "test-case",
            "wait... for",
            "Item 1 · Item 2 · Item 3 · Item 4",
        ] {
            #expect(normalized.contains(expected))
        }
    }

    @Test("Complete normalization preserves math, code, quotes, and paragraph breaks")
    func completeNormalization() {
        let messyText = """
        This is a   test´ with   multiple   spaces—and dashes…
        It has wrong    punctuation；and various•symbols⋅that need∙fixing。

        First paragraph with    multiple    spaces.


        Third paragraph   with   lots   of   spaces.
        Temperature: 98°F and calculation 2×3=6÷2 result.
        Code example: `array.map()` and "quoted text" with 'apostrophes'.
        """
        let cleanText = normalizer.normalizeText(messyText)
        for expected in [
            "test'", "spaces-and", "dashes...", "punctuation;", "symbols · that",
            "First paragraph with multiple spaces.", "Third paragraph with lots of spaces.",
            "98°F", "2×3=6÷2", "`array.map()`", "\"quoted text\"", "'apostrophes'", "spaces.\n\nThird paragraph",
        ] {
            #expect(cleanText.contains(expected))
        }
        #expect(!cleanText.contains("    "))
    }
}
