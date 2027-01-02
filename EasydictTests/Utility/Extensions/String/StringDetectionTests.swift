//
//  StringDetectionTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

/// Tests for String character detection extensions
@Suite("String Detection", .tags(.utilities, .unit))
struct StringDetectionTests {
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

    @Test("Japanese text detection")
    func japaneseTextDetection() {
        #expect("こんにちは".isJapaneseText, "Hiragana should be detected")
        #expect("コンピューター".isJapaneseText, "Katakana with prolonged sound mark should be detected")
        #expect("見つめ直す".isJapaneseText, "Mixed kanji and kana should be detected")
        #expect("人々".isJapaneseText, "Iteration mark should be detected")
        #expect("𠮷野家".isJapaneseText, "Kanji outside the BMP should be detected")
        #expect(!("日本文化を外から見つめ直す。".isJapaneseText), "Punctuation should not be detected")
        #expect(!("英語を、日本".isJapaneseText), "Comma should not be detected")
        #expect(!("ジョン・スミス".isJapaneseText), "Middle dot should not be detected")
        #expect(!("こんにちは 世界".isJapaneseText), "Space should not be detected")
        #expect(!("Hello".isJapaneseText), "English characters should not be detected as Japanese")
        #expect(!("".isJapaneseText), "Empty string should not be detected as Japanese")
    }

    @Test("Japanese sentence-like detection")
    func japaneseSentenceLikeDetection() {
        #expect("私は学生です".isJapaneseSentenceLike, "Copula ending should be detected")
        #expect("お元気ですか".isJapaneseSentenceLike, "Question ending should be detected")
        #expect("行きますか".isJapaneseSentenceLike, "Polite verb with a final particle should be detected")
        #expect("東京に行きます".isJapaneseSentenceLike, "Clause with a case particle should be detected")
        #expect("彼は来た".isJapaneseSentenceLike, "Clause with a topic particle should be detected")
        #expect(!("見つめる".isJapaneseSentenceLike), "Dictionary form should not be detected")
        #expect(!("行きます".isJapaneseSentenceLike), "Single polite verb should not be detected")
        #expect(!("励ます".isJapaneseSentenceLike), "Verb whose dictionary form ends in ます should not be detected")
        #expect(!("見つめ直す".isJapaneseSentenceLike), "Compound verb should not be detected")
        #expect(!("お疲れ様".isJapaneseSentenceLike), "Set phrase should not be detected")
        #expect(!("ありがとう".isJapaneseSentenceLike), "Single expression should not be detected")
    }

    @Test("Japanese word detection")
    func japaneseWordDetection() {
        #expect("見つめる".isJapaneseWord, "Dictionary form should be detected")
        #expect("見つめた".isJapaneseWord, "Conjugated form should be detected")
        #expect("見つめ直す".isJapaneseWord, "Compound verb should be detected")
        #expect("お疲れ様".isJapaneseWord, "Short phrase should be detected")
        #expect("「見つめる」".isJapaneseWord, "Quoted word should be detected")
        #expect(
            !("日本文化を外から見つめ直す".isJapaneseWord),
            "Text longer than the word limit should not be detected as a word"
        )
        #expect(!("私は学生です".isJapaneseWord), "Short sentence should not be detected as a word")
        #expect(!("お元気ですか".isJapaneseWord), "Short question should not be detected as a word")
        #expect(!("見つめる。".isJapaneseWord), "Word with punctuation should not be detected")
        #expect(!("".isJapaneseWord), "Empty string should not be detected as Japanese word")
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
