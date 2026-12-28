//
//  RegexTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/6.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - RegexTests

/// Unit tests for common regex patterns defined in Regex+Common.swift
@Suite("Regex Common Patterns Tests", .tags(.utilities, .unit))
struct RegexTests {
    @Test("Basic pattern valid and invalid matching")
    func basicPatternMatching() {
        let cases: [(name: String, regex: Regex<Substring>, valid: [String], invalid: [String])] = [
            ("Ellipsis", Regex.ellipsis, ["...", "待续...", "....", "…"], [".."]),
            ("ChineseText", Regex.chineseText, [
                "你好", "汉字", "简体中文繁體中文", "日本語テスト", "韓國",
            ], [
                "Hello", "123", "こんにちは", "한글",
            ]),
        ]
        for (name, regex, valid, invalid) in cases {
            for input in valid {
                #expect(input.contains(regex), "\(name) should match '\(input)'")
            }
            for input in invalid {
                #expect(!input.contains(regex), "\(name) should not match '\(input)'")
            }
        }
    }
}
