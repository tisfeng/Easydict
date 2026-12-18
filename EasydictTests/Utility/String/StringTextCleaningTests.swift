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

    @Test("Recover paragraph boundaries lost in AXSelectedText", arguments: [
        ("First.Second.", "First.\n\nSecond."),
        ("First. Second.", "First.\n\nSecond."),
        ("First.\nSecond.", "First.\n\nSecond."),
        ("段落一段落二 🐈", "段落一\r\n\r\n段落二 🐈"),
        ("A B C", "A\n \nB\nC"),
    ])
    func restoreSelectionLineBreaks(selection: String, copied: String) {
        #expect(selection.restoringSelectionLineBreaks(from: copied) == copied)
    }

    @Test("Keep the AX selection when Copy fails, differs, or removes a break", arguments: [
        ("First.Second.", nil),
        ("First.Second.", ""),
        ("First.Second.", "First.\n\nOther."),
        ("First.Second.", "First.\n\nSecond.\nExtra."),
        ("First.Second.", "First.\n\nSec"),
        ("A B C", "AB\n\nC"),
        ("A\nB C", "A B\n\nC"),
        ("A\n\nB C", "A\nB\n\nC"),
        ("A\nB", "A\r\nB"),
    ])
    func keepSelectionLineBreaks(selection: String, copied: String?) {
        #expect(selection.restoringSelectionLineBreaks(from: copied) == selection)
    }

    @Test("Exact string cleaning conversions")
    func exactStringCleaningConversions() {
        #expect("  hello \n world \t test  ".removingWhitespaceAndNewlines() == "helloworldtest")
        #expect("test@#$%.txt".removingPunctuationCharacters() == "test$txt")
        #expect("test+=$¥".removingSymbols() == "test")
        #expect("Hello, 世界! 123 café@#$".removingNonLetters() == "Hello世界café")
        #expect("Hello123world456test789".removingNumbers() == "Helloworldtest")
        #expect("Test٠١٢٣numbers".removingNumbers() == "Testnumbers")
        #expect("Test۱۲۳۴۵۶۷۸۹numbers".removingNumbers() == "Testnumbers")
        #expect("Hello123world456test".removingAlphabet() == "123456")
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
