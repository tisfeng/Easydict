//
//  StringDetectionTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

/// Tests for String character detection extensions
@Suite("String Detection", .tags(.utilities, .unit))
struct StringDetectionTests {
    @Test("Alphabet and letter string detection")
    func alphabetAndLetterDetection() {
        for (input, expected) in [("a", true), ("A", true), ("ab", false), ("", false), ("1", false), ("中", false)] {
            #expect(input.isAlphabet == expected)
        }
        for (input, expected) in [
            ("hello", true),
            ("こんにちは", true),
            ("world123", false),
            ("hello world", false),
            ("", false),
        ] {
            #expect(input.isLetterString == expected)
        }
    }

    @Test("Uppercase and lowercase detection")
    func caseDetection() {
        #expect("hello".isLowercaseLetter)
        #expect("HELLO".isUppercaseLetter)
        #expect(!"Hello".isLowercaseLetter)
        #expect(!"hello".isUppercaseLetter)
        #expect("hello".isLowercaseFirstChar)
        #expect(!"hello".isUppercaseFirstChar)
        #expect("Hello".isUppercaseFirstChar)
    }

    @Test("Word and single word detection")
    func wordDetection() {
        #expect("hello world test".firstWord == "hello")
        #expect("hello world test".lastWord == "test")
        #expect("single".firstWord == "single")
        #expect("single".lastWord == "single")
        #expect("".firstWord == "")
        #expect("".lastWord == "")

        #expect("hello".isSingleWord)
        #expect(!"hello world".isSingleWord)
        #expect(!"".isSingleWord)
        #expect(!"   ".isSingleWord)
    }

    @Test("Chinese, English word, and phrase detection")
    func languageWordAndPhraseDetection() {
        for (input, expected) in [("你好", true), ("世界", true), ("こんにちは", false), ("Hello", false), ("", false)] {
            #expect(input.isChineseText == expected)
        }
        for (input, expected) in [
            ("hello", true),
            ("world", true),
            ("hello world", false),
            ("hello-world", false),
            ("", false),
            ("你好", false),
        ] {
            #expect(input.isEnglishWord == expected)
        }
        for (input, expected) in [
            ("hello world", true),
            ("good morning", true),
            ("hello world test", false),
            ("helloworld", false),
            ("", false),
        ] {
            #expect(input.isEnglishPhrase == expected)
        }
    }

    @Test("List prefix detection")
    func listPrefixDetection() {
        for (input, expected) in [
            ("• First item", true),
            ("‧ Second item", true),
            ("∙ Third item", true),
            ("Normal item", false),
            ("•Item", false),
        ] {
            #expect(input.isPointFirstWord == expected)
        }
        for (input, expected) in [
            ("— First item", true),
            ("- Second item", true),
            ("– Third item", true),
            ("Normal item", false),
        ] {
            #expect(input.isDashFirstWord == expected)
        }
        for (input, expected) in [("1. Item", true), ("123. Test", true), ("Item 1", false), ("Normal", false)] {
            #expect(input.isNumberFirstWord == expected)
        }
        for (input, expected) in [
            ("• First item", true),
            ("- Second item", true),
            ("1. Third item", true),
            ("Normal item", false),
        ] {
            #expect(input.isListTypeFirstWord == expected)
        }
    }

    @Test("Number string detection", arguments: [
        ("12345", true),
        ("٠١٢٣", true),
        ("۱۲۳۴۵۶۷۸۹", true),
        ("hello123", false),
        ("", false),
    ])
    func numberStringDetection(input: String, expected: Bool) {
        #expect(input.isNumbers == expected)
    }

    @Test("End punctuation detection", arguments: [
        ("Hello.", true),
        ("World？", true),
        ("Test！", true),
        ("Great!", true),
        ("Hello world;", true),
        ("Quote:", true),
        ("text…", true),
        ("text..", true),
        ("Hello", false),
        ("text,", false),
        ("", false),
    ])
    func endPunctuationDetection(input: String, expected: Bool) {
        #expect(input.hasEndPunctuationSuffix == expected)
    }
}
