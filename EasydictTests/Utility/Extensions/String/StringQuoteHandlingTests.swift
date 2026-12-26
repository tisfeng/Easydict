//
//  StringQuoteHandlingTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/1/29.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for String quote handling extensions
@Suite("String Quote Handling", .tags(.utilities, .unit))
struct StringQuoteHandlingTests {
    @Test("Detect and remove matching quote pairs", arguments: [
        ("'text'", true, "text"),
        ("\"text\"", true, "text"),
        ("\u{201C}text\u{201D}", true, "text"),
        ("text", false, "text"),
        ("'text", false, "'text"),
        ("text'", false, "text'"),
    ])
    func quoteHandling(input: String, hasPair: Bool, expected: String) {
        #expect(input.hasQuotesPair == hasPair)
        #expect(input.tryToRemoveQuotes() == expected)
    }
}
