//
//  OCRTextProcessingChineseTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

// MARK: - OCRTextProcessingChineseTests

@Suite("OCR Processing Chinese Text", .tags(.ocr, .unit))
struct OCRTextProcessingChineseTests {
    let normalizer = OCRTextNormalizer(metrics: OCRSection(language: .simplifiedChinese))

    @Test("Normalizes Chinese punctuation, spacing, and symbols while preserving code, decimals, and URLs")
    func chineseTextNormalization() {
        let punctuated = normalizer.normalizeText("你好,世界. array.map() 这是一个测试;对吗?当然!价格是99.99元.")
        for expected in ["你好，世界。", "array.map()", "测试；对吗？", "当然！", "99.99", "元。"] {
            #expect(punctuated.contains(expected))
        }

        let spaced = normalizer.normalizeText("这是一个    测试文本，   包含多个    空格和   标点符号。")
        #expect(spaced == "这是一个 测试文本， 包含多个 空格和 标点符号。" && !spaced.contains("    "))

        let mixed = normalizer.normalizeText("""
        欢迎使用   Easydict翻译软件!
        支持多种语言，包括English,   Japanese，Korean等。
        价格：免费版0.00元；专业版99.99元.
        访问网站：https://easydict.app 或 easydict.app  了解更多信息。
        """)
        for expected in ["软件！", "English， Japanese，Korean等。", "0.00", "元。", "https://easydict.app", "Easydict翻译"] {
            #expect(mixed.contains(expected))
        }
        #expect(!mixed.contains("   "))

        let symbols = normalizer.normalizeText("包含各种符号•如点号⋅和省略号… 如：省略...以及中文日常省略号。。。")
        for expected in ["符号 · 如", "点号 · 和", "省略号...", "省略...以及", "中文日常省略号。。。"] {
            #expect(symbols.contains(expected))
        }
    }
}
