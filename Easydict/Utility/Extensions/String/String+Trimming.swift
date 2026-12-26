//
//  String+Trimming.swift
//  Easydict
//
//  Created by tisfeng on 2024/4/29.
//  Copyright © 2024 izual. All rights reserved.
//

import Foundation

extension String {
    func prefixChars(_ maxLength: Int = 200) -> String {
        String(prefix(maxLength)) + (count > maxLength ? "..." : "")
    }

    var prefix20: String {
        prefixChars(20)
    }

    var prefix200: String {
        prefixChars(200)
    }

    /// Trim whitespaces and newlines.
    func trim() -> String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Trim whitespace/newlines and cap the length.
    func trimToMaxLength(_ maxLength: Int) -> String {
        let trimmed = trim()
        if trimmed.count > maxLength {
            return String(trimmed.prefix(maxLength))
        }
        return trimmed
    }

    func truncated(_ maxLength: Int) -> String {
        // Provider limits and regex offsets are expressed in UTF-16 code units.
        let text = self as NSString
        return text.length > maxLength ? text.substring(to: maxLength) : self
    }

    /// Replace all newlines with whitespaces.
    /// For line breaks, currently macOS is `\n`, previously used `\r`, Windows is `\r\n`.
    func replacingNewlinesWithWhitespace() -> String {
        replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
