//
//  ListRegexTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/8/3.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import RegexBuilder
import Testing

/// Unit tests for list-related regex patterns defined in Regex+List.swift
@Suite("List Regex Patterns Tests", .tags(.utilities, .unit))
struct ListRegexTests {
    @Test("List With Dot Pattern")
    func listWithDotPattern() {
        let regex = Regex.listWithDotPattern
        let valid = [
            "1. First item", "  2. Second item", "\t3. Tab indented", "123. Number item",
            "1.保持版本控制", "1.No space after dot",
            "a. Letter list", "A. Capital letter list", "d. Last letter", "  b. Indented letter",
            "\tc. Tab indented letter",
            "a.Something",
            "a) Letter with parentheses", "B) Capital letter with parentheses", "c） Letter with Chinese parentheses",
            "i. Roman numeral list", "IV. Roman numeral list", "x. Roman ten", "  v. Indented roman",
        ]
        let invalid = [
            "1.5 Not a list", "3.14159", "1.2.3",
            "h. Letter outside range", "M. Letter outside range", "z. Letter outside range",
            "h) Letter outside range", "M) Letter outside range", "z) Letter outside range",
            "ab. Multiple letters", "Mr. Smith",
            "1) Parentheses list", "2） Chinese parentheses",
            "• Bullet point", "- Dash bullet", "* Asterisk bullet", "[1] Bracketed number",
            "1", ". No prefix", "  . Just dot", "", "  ",
        ]
        for input in valid { #expect(input.contains(regex), "Should match: '\(input)'") }
        for input in invalid { #expect(!input.contains(regex), "Should NOT match: '\(input)'") }
    }

    @Test("List Marker Pattern")
    func listMarkerPattern() {
        let regex = Regex.listMarkerPattern
        let valid = [
            "1. First item", "  2. Second item", "1.保持版本控制", "1.No space after dot",
            "1) First item", "  2) Second item", "1） Chinese parenthesis", "  2） Indented Chinese parenthesis",
            "a. Letter list", "A. Capital letter list", "a) Letter with parenthesis",
            "c） Letter with Chinese parenthesis",
            "a.Something",
            "i. Roman numeral list", "IV. Roman numeral list", "x. Roman ten",
            "• Bullet point", "- Dash bullet", "* Asterisk bullet", "§ Section symbol", "¶ Paragraph symbol",
            "► Arrow bullet", "▪ Square bullet", "▫ Hollow square bullet", "○ Circle bullet", "● Filled circle bullet",
            "◦ Small circle bullet", "◾ Black medium small square", "◽ White medium small square",
            "  • Indented bullet", "\t- Tab indented bullet",
            "[1] Bracketed number", "[42] Multi-digit bracketed", "  [5] Indented bracketed",
            "\t[7] Tab indented bracketed",
        ]
        let invalid = [
            "1.5 Not a list", "3.14159", "1.2.3",
            "h. Letter outside range", "M. Letter outside range", "z. Letter outside range",
            "ab. Multiple letters", "Mr. Smith",
            "•no space after bullet", "-no space after dash", "*no space after asterisk", "[1]no space after bracket",
            "1", ". No prefix", "  . Just dot", "", "  ",
        ]
        for input in valid { #expect(input.contains(regex), "Should match: '\(input)'") }
        for input in invalid { #expect(!input.contains(regex), "Should NOT match: '\(input)'") }
    }
}
