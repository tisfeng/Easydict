//
//  StringCommentHandlingTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/1/29.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for String comment handling extensions
@Suite("String Comment Handling", .tags(.utilities, .unit))
struct StringCommentHandlingTests {
    @Test("Comment symbol detection", arguments: [
        ("# This is a comment\n// Another comment", true),
        ("# Comment\nNot a comment", false),
        ("/* Block comment */\n* Another", false),
        ("Normal text\n// Comment", false),
        ("// Only comments\n# More comments\n* And more", true),
        ("", false),
        ("   # Indented comment", true),
    ])
    func commentSymbolDetection(input: String, expected: Bool) {
        #expect(input.allLineStartsWithCommentSymbol() == expected)
    }

    @Test("Comment block removal")
    func commentBlockRemoval() {
        let result = "// This is a comment\n// with multiple lines".removingCommentBlockSymbols()
        #expect(result.contains("This is a comment"))
        #expect(result.contains("with multiple lines"))
        #expect(!result.contains("//"))
    }
}
