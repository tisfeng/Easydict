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
    @Test("File timestamps optionally include milliseconds")
    func fileTimestamps() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123)
        let seconds = String.fileTimestampFormatter()
        let milliseconds = String.fileTimestampFormatter(includingMilliseconds: true)
        seconds.timeZone = .gmt
        milliseconds.timeZone = .gmt

        #expect(seconds.string(from: date) == "2023-11-14_22.13.20")
        #expect(milliseconds.string(from: date) == "2023-11-14_22.13.20.123")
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
