//
//  StringTextCleaningTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for String text cleaning extensions
@Suite("String Text Cleaning", .tags(.utilities, .unit))
struct StringTextCleaningTests {
    @Test("Remove all non-normal characters", arguments: [
        "Hello, 世界! 123 café@#$%",
        "  Hello，世界！123 café@#$  \n\n  ",
    ])
    func removeNonNormalCharacters(input: String) {
        let cleaned = input.removingNonNormalCharacters()
        #expect(cleaned.contains("Hello") && cleaned.contains("世界") && cleaned.contains("café"))
        for removed in [",", "!", "，", "！", "123", "@", "#", "$", "%", " ", "\n"] {
            #expect(!cleaned.contains(removed))
        }
    }

    @Test("Exact string cleaning conversions")
    func exactStringCleaningConversions() {
        #expect("  hello \n world \t test  \n\n  ".removingWhitespaceAndNewlineCharacters() == "helloworldtest")
        #expect("Hello, world! How are you? Good; fine."
            .removingPunctuationCharacters() == "Hello world How are you Good fine")
        #expect("你好，世界！你好吗？".removingPunctuationCharacters2() == "你好世界你好吗")
        #expect("Hello123world456test789".removingNumbers() == "Helloworldtest")
        #expect("Test٠١٢٣numbers".removingNumbers() == "Testnumbers")
        #expect("Test۱۲۳۴۵۶۷۸۹numbers".removingNumbers() == "Testnumbers")
        #expect("Hello123world456test".removingAlphabet() == "123456")
        #expect("Hello_world-123.Test".removingAlphabet2() == "123.")
        #expect("Helloworld123".removingAlphabetAndNumbers().isEmpty)
    }

    @Test("Remove symbols and math symbols")
    func removeSymbolsAndMathSymbols() {
        let cleanedSymbols = "+Hello@world#$test%café^🚀".removingSymbolCharacterSet()
        #expect(cleanedSymbols.contains("Hello") && cleanedSymbols.contains("world") && cleanedSymbols
            .contains("test") && cleanedSymbols.contains("café"))
        for removed in ["+", "^", "$", "🚀"] {
            #expect(!cleanedSymbols.contains(removed))
        }

        let cleanedMath = "2+2=4√5×6=7∑8π".removingSymbolCharacterSet()
        for kept in ["2", "4", "5", "6", "7", "8", "π"] {
            #expect(cleanedMath.contains(kept))
        }
        for removed in ["+", "=", "√", "×", "∑"] {
            #expect(!cleanedMath.contains(removed))
        }
    }
}
