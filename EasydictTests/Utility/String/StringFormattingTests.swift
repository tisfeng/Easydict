//
//  StringFormattingTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/29.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

/// Tests for String formatting and text normalization extensions
@Suite("String Formatting", .tags(.utilities, .unit))
struct StringFormattingTests {
    @Test("File timestamp styles preserve existing filename formats")
    func fileTimestampStyles() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123)
        #expect(String.fileTimestamp(from: date, timeZone: .gmt) == "2023-11-14_22.13.20")
        #expect(String.fileTimestamp(from: date, style: .milliseconds, timeZone: .gmt) == "2023-11-14_22.13.20.123")

        let cliFormatter = DateFormatter()
        cliFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        cliFormatter.timeZone = .gmt
        #expect(String.fileTimestamp(from: date, style: .hyphenatedSeconds, timeZone: .gmt) == cliFormatter
            .string(from: date))
    }

    @Test("Word segmentation", arguments: [
        ("key_value", "key value"),
        ("LaTeX", "LaTeX"),
        ("'UIKit'", "UIKit"),
        ("simpleWord", "simple Word"),
        ("", ""),
        ("test_case", "test case"),
    ])
    func wordSegmentation(input: String, expected: String) {
        #expect(input.segmentWords() == expected)
    }

    @Test("Newline replacement with whitespace", arguments: [
        ("line1\nline2", "line1 line2"),
        ("line1\n\nline2", "line1  line2"),
        ("line1   \n   line2", "line1       line2"),
        ("single line", "single line"),
        ("", ""),
        ("\nleading newline", " leading newline"),
    ])
    func newlineReplacement(input: String, expected: String) {
        #expect(input.replacingNewlinesWithWhitespace() == expected)
    }
}
