//
//  StringQuoteHandlingTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/29.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for String quote handling extensions
@Suite("String Quote Handling", .tags(.utilities, .unit))
struct StringQuoteHandlingTests {
    @Test("Quote pair detection", arguments: [
        ("'text'", true),
        ("\"text\"", true),
        ("\u{201C}text\u{201D}", true),
        ("text", false),
        ("'text", false),
        ("text'", false),
    ])
    func quotePairDetection(input: String, expected: Bool) {
        #expect(input.hasQuotesPair == expected)
    }

    @Test("Quote removal", arguments: [
        ("'text'", "text"),
        ("\"text\"", "text"),
        ("\u{201C}text\u{201D}", "text"),
        ("text", "text"),
        ("'text", "'text"),
        ("text'", "text'"),
    ])
    func quoteRemoval(input: String, expected: String) {
        #expect(input.tryToRemoveQuotes() == expected)
    }
}
