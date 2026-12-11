//
//  StringCommentHandlingTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/29.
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

    @Test("Comment prefix removal", arguments: [
        ("// Comment", "Comment"),
        ("# Hash comment", "Hash comment"),
        ("* Asterisk comment", "Asterisk comment"),
        ("    // Indented comment", "Indented comment"),
        ("Normal text", "Normal text"),
    ])
    func commentPrefixRemoval(input: String, expected: String) {
        #expect(input.removeCommentSymbolPrefix() == expected)
    }

    @Test("Inline comment removal", arguments: [
        ("// Comment at start", "Comment at start"),
        ("Comment at end //", "Comment at end"),
        ("Comment // in // middle", "Comment in middle"),
        ("# Hash comment", "Hash comment"),
        ("Normal text", "Normal text"),
    ])
    func inlineCommentRemoval(input: String, expected: String) {
        #expect(input.removeCommentSymbols() == expected)
    }
}
