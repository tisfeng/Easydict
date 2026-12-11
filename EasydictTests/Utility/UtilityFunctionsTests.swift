//
//  UtilityFunctionsTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import RegexBuilder
import Testing

/// Tests for utility functions and helper methods
@Suite("Utility Functions", .tags(.utilities, .unit))
struct UtilityFunctionsTests {
    @Test("AES Encryption and Decryption")
    func testAES() {
        let text = "123"
        #expect(text.encryptAES().decryptAES() == text)
    }

    @Test("Filter Think Tags", arguments: [
        ("<think>hello", ""),
        ("<think></think>hello", "hello"),
        ("<think>hello</think>world", "world"),
        ("hello<think>world</think>", "hello<think>world</think>"),
        ("no tags here", "no tags here"),
        ("", ""),
    ])
    func testFilterThinkTags(input: String, expected: String) {
        #expect(input.filterThinkTagContent() == expected)
    }

    @Test("String detection helpers")
    func testStringDetectionHelpers() {
        for (input, expected) in [
            ("你好", true),
            ("開門", true),
            ("hello", false),
            ("123", false),
            ("你好world", false),
            ("", false),
        ] {
            #expect(input.isChineseTextByRegex == expected)
        }
        for (input, expected) in [
            ("你好世界", true),
            ("你好world", true),
            ("开门", true),
            ("開門", false),
            ("hello", false),
            ("", false),
        ] {
            #expect(input.isSimplifiedChinese == expected)
        }
        for (input, expected) in [
            ("a", true),
            ("Z", true),
            ("1", false),
            ("你", false),
            ("à", false),
            ("ab", false),
            ("", false),
        ] {
            #expect(input.isEnglishAlphabet == expected)
        }
        for (input, expected) in [
            ("hello", true),
            ("World", true),
            ("hello123", false),
            ("hello你好", false),
            ("café", false),
            ("", false),
        ] {
            #expect(input.isEnglishText == expected)
        }
        for (input, expected) in [
            ("a", true),
            ("Z", true),
            ("à", true),
            ("ñ", true),
            ("ü", true),
            ("你", false),
            ("1", false),
            ("ab", false),
            ("", false),
        ] {
            #expect(input.isLatinAlphabet == expected)
        }
        for (input, expected) in [
            ("hello", true),
            ("café", true),
            ("naïve", true),
            ("español", true),
            ("hello123", false),
            ("hello你好", false),
            ("", false),
        ] {
            #expect(input.isLatinText == expected)
        }
        for (input, expected) in [
            ("0", true),
            ("123", true),
            ("a", false),
            ("你", false),
            ("12a", false),
            ("1 2", false),
            ("", false),
        ] {
            #expect(input.isNumeric == expected)
        }
        for (input, expected) in [
            ("12345", true),
            ("123a", true),
            ("12ab", false),
            ("1abc", false),
            ("hello", false),
            ("", false),
        ] {
            #expect(input.isNumericHeavy == expected)
        }
    }

    @Test("Chinese conversion and round-trip")
    func testChineseConversion() {
        let pairs = [("開門", "开门"), ("門", "门"), ("學習", "学习"), ("電腦", "电脑"), ("現在", "现在")]
        for (traditional, simplified) in pairs {
            #expect(traditional.toSimplifiedChinese() == simplified)
            #expect(simplified.toTraditionalChinese() == traditional)
            #expect(simplified.toTraditionalChinese().toSimplifiedChinese() == simplified)
            #expect(traditional.toSimplifiedChinese().toTraditionalChinese() == traditional)
        }
        for unchanged in ["你好", "中文", "hello", "123", ""] {
            #expect(unchanged.toSimplifiedChinese() == unchanged)
            #expect(unchanged.toTraditionalChinese() == unchanged)
        }
    }

    @Test("Character removal functions")
    func testCharacterRemovalFunctions() {
        #expect("hello world\n\ttest".removingWhitespaceAndNewlines() == "helloworldtest")
        #expect("test@#$%.txt".removingPunctuationCharacters() == "test$txt")
        #expect("test+=$¥".removingSymbols() == "test")
        #expect("Hello, 世界! 123 café@#$".removingNonLetters() == "Hello世界café")
    }

    @Test("Word Components Extraction", arguments: [
        ("hello world", ["hello", "world"]),
        ("你好世界", ["你", "好", "世", "界"]),
        ("包括Google翻译、DeepL翻译等", ["包", "括", "Google", "翻", "译", "DeepL", "翻", "译", "等"]),
        ("hello你好world", ["hello", "你", "好", "world"]),
        ("123apple香蕉!", ["123apple", "香", "蕉"]),
        ("Mix中英文Text测试", ["Mix", "中", "英", "文", "Text", "测", "试"]),
        ("@tisfeng #Easydict", ["@tisfeng", "#Easydict"]),
        ("\"Hello\"!", ["\"Hello\""]),
        ("hi-hello, world", ["hi-hello", "world"]),
        ("scpl.example.com", ["scpl.example.com"]),
        ("mechanism/protocol", ["mechanism/protocol"]),
        ("   ,!?", []),
        ("", []),
    ])
    func testWordComponentsExtraction(input: String, expected: [String]) {
        #expect(input.wordComponents == expected)
    }
}
