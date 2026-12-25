//
//  String+Quotes.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

// MARK: - Quote Detection

extension String {
    /// Quote pairs for matching
    private static let quotePairs: [String: String] = [
        "\"": "\"",
        "'": "'",
        "`": "`",
        "“": "”",
        "‘": "’",
        "«": "»",
        "‹": "›",
        "「": "」",
        "『": "』",
        "《": "》",
        "〈": "〉",
        "﹁": "﹂",
        "﹃": "﹄",
    ]

    /// Get prefix quote characters from the beginning of the string
    var prefixQuote: String {
        guard unicodeScalars.first != nil else { return "" }

        var quotes = ""
        for scalar in unicodeScalars {
            let char = String(scalar)
            if Self.quotePairs.keys.contains(char) {
                quotes.append(char)
            } else {
                break
            }
        }
        return quotes
    }

    /// Get suffix quote characters from the end of the string
    var suffixQuote: String {
        guard unicodeScalars.last != nil else { return "" }

        var quotes = ""
        for scalar in unicodeScalars.reversed() {
            let char = String(scalar)
            if Self.quotePairs.values.contains(char) {
                quotes.insert(contentsOf: char, at: quotes.startIndex)
            } else {
                break
            }
        }
        return String(quotes.reversed())
    }

    /// Check if string starts and ends with specified strings
    func isStartAndEnd(with start: String, end: String) -> Bool {
        guard count >= 2 else { return false }
        return hasPrefix(start) && hasSuffix(end)
    }

    /// Remove start and end strings if both present
    func removingStartAndEnd(with start: String, end: String) -> String {
        let substringLength = count - start.count - end.count
        guard isStartAndEnd(with: start, end: end), substringLength > 0 else { return self }

        let startIndex = index(startIndex, offsetBy: start.count)
        let endIndex = index(startIndex, offsetBy: substringLength)
        return String(self[startIndex ..< endIndex])
    }

    /// Remove matching quote pairs from both ends
    var tryRemovingQuotes: String {
        var text = self
        let prefixQuote = text.prefixQuote
        let suffixQuote = text.suffixQuote

        if prefixQuote.count == suffixQuote.count,
           let matchingSuffix = Self.quotePairs[prefixQuote],
           suffixQuote == matchingSuffix {
            text = text.removingStartAndEnd(with: prefixQuote, end: suffixQuote)
        }

        return text
    }

    /// Check if string has matching quote pairs
    var hasQuotesPair: Bool {
        !tryRemovingQuotes.isEmpty && tryRemovingQuotes != self
    }
}
