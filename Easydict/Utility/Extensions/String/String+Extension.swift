//
//  String+Extension.swift
//  Easydict
//
//  Created by tisfeng on 2024/4/29.
//  Copyright © 2024 izual. All rights reserved.
//

import AppKit
import Foundation

extension String {
    var boolValue: Bool {
        (self as NSString).boolValue
    }

    func prefixChars(_ maxLength: Int = 200) -> String {
        String(prefix(maxLength)) + (count > maxLength ? "..." : "")
    }

    var prefix20: String {
        prefixChars(20)
    }

    var prefix200: String {
        prefixChars(200)
    }

    func suffixChars(_ maxLength: Int = 200) -> String {
        (count > maxLength ? "..." : "") + String(suffix(maxLength))
    }

    var suffix20: String {
        suffixChars(20)
    }

    var suffix200: String {
        suffixChars(200)
    }

    /// Trim whitespaces and newlines.
    func trim() -> String {
        trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// Remove prefix string
    func removePrefix(_ prefix: String) -> String {
        guard hasPrefix(prefix) else { return self }
        return String(dropFirst(prefix.count))
    }

    /// Copy string to pasteboard.
    @discardableResult
    func copyToPasteboard() -> Bool {
        guard !isEmpty else {
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(self, forType: .string)
    }
}
