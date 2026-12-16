//
//  OCRPunctuationTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for OCR punctuation normalization across different languages
@Suite("OCR Punctuation", .tags(.ocr, .unit))
struct OCRPunctuationTests {
    @Test("Normalizes punctuation per target script while preserving decimals", arguments: [
        (
            Language.english,
            "Hello，world。This is a test；right？Yes！",
            ["Hello,", "world.", "test;", "right?", "Yes!"]
        ),
        (
            .simplifiedChinese,
            "你好,世界.这是测试;对吗?是的!价格是10.99元",
            ["你好，", "世界。", "测试；", "对吗？", "是的！", "10.99"]
        ),
        (
            .korean,
            "안녕하세요，세계。테스트입니다；맞나요？네！",
            ["안녕하세요,", "세계.", "테스트입니다;", "맞나요?", "네!"]
        ),
        (
            .japanese,
            "こんにちは,世界.テストです;そうですか?はい!",
            ["こんにちは，", "世界。", "テストです；", "そうですか？", "はい！"]
        ),
    ])
    func normalizesPunctuationByLanguage(language: Language, input: String, expectedFragments: [String]) {
        let normalized = OCRTextNormalizer(metrics: OCRSection(language: language)).normalizeText(input)
        for fragment in expectedFragments {
            #expect(normalized.contains(fragment))
        }
    }

    @Test("Protects URLs, emails, file paths, and code during Chinese punctuation conversion")
    func preservesProtectedContentInChineseText() {
        let input = "访问网站 https://easydict.app, 或者邮箱 test@example.com. 文件在 C:/Users/file.txt, 代码是 array.map()."
        let normalized = OCRTextNormalizer(metrics: OCRSection(language: .simplifiedChinese)).normalizeText(input)
        for expected in ["https://easydict.app", "test@example.com", "C:/Users/file.txt", "array.map()", "，", "。"] {
            #expect(normalized.contains(expected))
        }
    }
}
