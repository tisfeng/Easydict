//
//  RegexTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/6.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import RegexBuilder
import Testing

// MARK: - RegexTests

/// Unit tests for common regex patterns defined in Regex+Common.swift
@Suite("Regex Common Patterns Tests", .tags(.utilities, .unit))
struct RegexTests {
    @Test("Basic pattern valid and invalid matching")
    func basicPatternMatching() {
        let cases: [(name: String, regex: Regex<Substring>, valid: [String], invalid: [String])] = [
            ("URL", Regex.url, [
                "https://example.com",
                "http://subdomain.example.co.uk/path",
                "https://google.com/search?q=test",
                "http://localhost:8080",
            ], [
                "example.com",
                "ftp://example.com",
                "https://中文域名.测试",
            ]),
            ("Domain", Regex.domain, [
                "easydict.app",
                "translate.google.com",
                "example.co.uk",
            ], [
                "localhost",
                "example",
                "a.b",
                "中文.域名.测试",
            ]),
            ("Email", Regex.email, [
                "user@example.com",
                "test.email+tag@subdomain.example.co.uk",
                "first.last@company.net",
            ], [
                "invalid.email",
                "@domain.com",
                "user@",
                "用户@域名.测试",
            ]),
            ("FilePath", Regex.filePath, [
                "C:\\Users\\file.txt",
                "D:/Documents/image.png",
                "E:\\Program Files\\app.exe",
            ], [
                "/home/user/document.pdf",
                "~/Documents/file.txt",
                "file.txt",
            ]),
            ("CodePattern", Regex.codePattern, [
                "array.length",
                "user.getName",
                "_private.method",
            ], [
                "123.invalid",
                "obj.",
                ".method",
            ]),
            ("FunctionCall", Regex.functionCall, [
                "array.map()",
                "obj.toString()",
                "_helper.process()",
            ], [
                "array.map",
                "function()",
                "obj.method(arg)",
                "func (param)",
            ]),
            ("AdjacentParentheses", Regex.adjacentParentheses, [
                "func(param)",
                "calculate(10, 20)",
                "a()",
                "1(value)",
            ], [
                "func (param)",
                "(standalone)",
                "only text",
            ]),
            ("Decimal", Regex.decimal, ["10.99", "3.14159", "0.5"], ["10", ".5", "10."]),
            ("NumberLike", Regex.numberLikePattern, [
                "10.99", "1.2.3", "10.5.7.129", "1.0",
            ], [
                "10", ".5", "10.", "1..3", "", "a.b", "just.letters", "2.1.0.beta1", "5.1.2.RELEASE",
            ]),
            ("Ellipsis", Regex.ellipsis, ["...", "待续...", "...."], [".."]),
            ("MultipleHorizontalWhitespace", Regex.multipleHorizontalWhitespace, [
                "Hello    world", "text  \t  more", "word\t\t\ttab",
            ], [
                "single space", "no spaces", "line\nbreak",
            ]),
            ("NumberPatternWithSpacing", Regex.numberPatternWithSpacing, [
                "1 . 2 . 3", "10.99", "1 .2. 3 . 4", "192 . 168.1. 1",
            ], [
                "10", ".5", "10.", "1..3", "", "a.b", "just.letters", "1 . 2 . alpha",
            ]),
            ("ExcessiveNewlines", Regex.excessiveNewlines, [
                "Line1\n\n\n\nLine2", "Text\n\n\nMore",
            ], [
                "Line1\nLine2", "Line1\n\nLine2",
            ]),
            ("WhitespaceAfterNewline", Regex.whitespaceAfterNewline, [
                "Line1\n   Line2", "Text\n\t\tMore", "Start\n \t End",
            ], [
                "Line1\nLine2", "Text\n\nMore",
            ]),
            ("WhitespaceBeforeNewline", Regex.whitespaceBeforeNewline, [
                "Line1   \nLine2", "Text\t\t\nMore", "Start \t\nEnd",
            ], [
                "Line1\nLine2", "Text\n\nMore",
            ]),
            ("LowercaseLAsI", Regex.lowercaseLAsI, [
                "l think", "l.", "l,", "l!", "Hello l",
            ], [
                "hello", "la", "l1",
            ]),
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

    @Test("Embedded pattern extraction excludes trailing punctuation and non-matching prefixes")
    func embeddedMatchExtraction() {
        let cases: [(Regex<Substring>, String, String)] = [
            (Regex.url, "Visit https://example.com, it's great!", "https://example.com"),
            (Regex.domain, "Visit google.com.", "google.com"),
            (Regex.email, "Contact user@domain.com, thanks", "user@domain.com"),
            (Regex.numberPatternWithSpacing, "version.1.2", "1.2"),
            (Regex.numberPatternWithSpacing, "app version 1.2.3 is here", "1.2.3"),
        ]
        for (regex, input, expected) in cases {
            #expect(input.firstMatch(of: regex).map { String($0.output) } == expected)
        }
    }

    @Test("Capture group extraction for spacing and punctuation patterns")
    func captureGroupExtraction() throws {
        let decimalCases = [("10 . 99", "10", "99"), ("3.14", "3", "14"), ("0 .5", "0", "5"), ("7\t.\t8", "7", "8")]
        for (input, first, second) in decimalCases {
            let match = try #require(input.firstMatch(of: Regex.decimalWithSpacing))
            #expect((String(match.1), String(match.2)) == (first, second))
        }
        let multiDotMatch = try #require("10.99.1".firstMatch(of: Regex.decimalWithSpacing))
        #expect((String(multiDotMatch.1), String(multiDotMatch.2)) == ("10", "99"))
        #expect("abc.def".firstMatch(of: Regex.decimalWithSpacing) == nil)

        for (input, expected) in [("Hello , world", ","), ("Test   !", "!"), ("Question ?", "?"), ("End .", ".")] {
            let match = try #require(input.firstMatch(of: Regex.whitespaceBeforePunctuation))
            #expect(String(match.1) == expected)
        }
        #expect("Hello,world".firstMatch(of: Regex.whitespaceBeforePunctuation) == nil)
        #expect("Normal text".firstMatch(of: Regex.whitespaceBeforePunctuation) == nil)

        for (input, punct, ch) in [
            ("Hello,world", ",", "w"),
            ("Test!Now", "!", "N"),
            ("Question?Answer", "?", "A"),
            ("End.Start", ".", "S"),
        ] {
            let match = try #require(input.firstMatch(of: Regex.punctuationWithoutSpace))
            #expect((String(match.1), String(match.2)) == (punct, ch))
        }
        #expect("Hello, world".firstMatch(of: Regex.punctuationWithoutSpace) == nil)
        #expect("End.".firstMatch(of: Regex.punctuationWithoutSpace) == nil)
    }

    @Test("Character classes match expected single characters")
    func characterClasses() {
        let cases: [(CharacterClass, [String], [String])] = [
            (.asciiLetters, ["a", "Z"], ["5", "_", "中"]),
            (.asciiDigits, ["0", "5", "9"], ["a", "_"]),
            (.asciiAlphanumeric, ["a", "Z", "5"], ["_", "中"]),
            (.asciiWords, ["a", "5", "_"], ["中"]),
            (.cjkChars, ["中", "文", "试"], ["a", "5", "_", " ", "ひ", "한"]),
            (.domainChars, ["a", "5", "-"], ["_", "."]),
            (.emailLocalChars, ["a", "5", "_", ".", "+", "-"], []),
            (.emailDomainChars, ["a", "5", ".", "-"], ["_", "+"]),
        ]
        for (charClass, valid, invalid) in cases {
            let regex = Regex { charClass }
            for ch in valid {
                #expect(ch.wholeMatch(of: regex) != nil)
            }
            for ch in invalid {
                #expect(ch.wholeMatch(of: regex) == nil)
            }
        }
    }
}
