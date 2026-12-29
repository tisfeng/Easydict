//
//  UtilityFunctionsTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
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

    @Test("Resolve regional tags without losing supported language variants", arguments: [
        ("en-US", TranslationLanguage.english),
        ("pt-PT", .portuguese),
        ("pt-br", .brazilianPortuguese),
        ("zh-CN", .simplifiedChinese),
        ("zh-HK", .traditionalChinese),
        ("zh-Hans-TW", .simplifiedChinese),
        ("sr-Latn", .auto),
        ("und", .auto),
        ("zz-ZZ", .auto),
    ])
    func resolveLanguageTag(code: String, expected: TranslationLanguage) {
        #expect(TranslationLanguage.language(fromCode: code) == expected)
    }

    @Test("Distinguish Chinese, ASCII, Latin and numeric text")
    func testStringDetectionHelpers() {
        #expect("開門".isChineseTextByRegex)
        #expect(!"你好world".isChineseTextByRegex)
        #expect("你好world".isSimplifiedChinese)
        #expect(!"開門".isSimplifiedChinese)
        #expect(!"hello".isSimplifiedChinese)

        #expect("Z".isEnglishAlphabet)
        #expect(!"à".isEnglishAlphabet)
        #expect("à".isLatinAlphabet)
        #expect(!"你".isLatinAlphabet)
        #expect("hello".isEnglishText)
        #expect(!"café".isEnglishText)
        #expect("café".isLatinText)
        #expect(!"hello你好".isLatinText)

        #expect("123".isNumeric)
        #expect(!"12a".isNumeric)
        #expect(!"1234567abc".isNumericHeavy)
        #expect("12345678ab".isNumericHeavy)
        #expect(!"".isNumericHeavy)
    }

    @Test("Chinese conversion preserves non-Chinese text")
    func testChineseConversion() {
        #expect("開門 ABC".toSimplifiedChinese() == "开门 ABC")
        #expect("开门 ABC".toTraditionalChinese() == "開門 ABC")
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
