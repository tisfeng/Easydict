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
