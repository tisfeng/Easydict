//
//  String+ChineseGenre.swift
//  Easydict
//
//  Created by tisfeng on 2025/3/31.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

// MARK: - Chinese Text Features

extension String {
    /// Calculate the ratio of classical Chinese characters in text
    func calculateClassicalChineseMarkerRatio() -> Double {
        calculateLinguisticFeatureRatio(for: ChineseMarker.Prose.particles)
    }

    /// Calculate the ratio of modern Chinese characters in text
    func calculateModernChineseMarkerRatio() -> Double {
        calculateLinguisticFeatureRatio(for: ChineseMarker.Modern.particles)
    }

    /// Calculate the ratio of specific linguistic features in text
    func calculateLinguisticFeatureRatio(for features: [String]) -> Double {
        let cleanText = removingPunctuationCharacters().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return 0.0 }

        let totalChars = cleanText.count
        let featureCount = countOccurrences(of: features)

        let matches = findMatchedPatterns(in: features)
        logInfo("Found linguistic features: \(matches)")

        // Calculate ratio
        return Double(featureCount) / Double(totalChars)
    }

    /// Calculate the count of occurrences in the text
    /// - Parameter elements: Array of elements to count occurrences
    /// - Returns: Total number of occurrences in the text. e.g. "这是一个的的的啊啊测试文本", ["的", "啊"] -> 5 (total occurrences)
    func countOccurrences(of elements: [String]) -> Int {
        elements.reduce(0) { count, element in
            count + components(separatedBy: element).count - 1
        }
    }

    /// Find matched elements in the given pattern list
    /// - Parameter patterns: Array of elements to check
    /// - Returns: Array of matched elements. e.g. "这是一个的的的啊啊测试文本", ["的", "啊"] -> ["的", "啊"]
    func findMatchedPatterns(in patterns: [String]) -> [String] {
        patterns.filter { contains($0) }
    }
}

// MARK: - Split Text into Lines

// This extension provides functionality to split text into lines based on specified separators.

extension String {
    /// Split text into lines with separators.
    /// - Parameters:
    ///   - separators: Additional separators to split lines, default is "\n".
    ///   - omittingEmptySubsequences: Whether to omit empty subsequences, default is false.
    /// - Returns: Array of lines
    ///
    /// - Note:
    /// If the text contains only one line, split it with "。"
    func splitTextIntoLines(
        separators: [String] = ["\n"],
        omittingEmptySubsequences: Bool = false
    )
        -> [String] {
        let lines = splitIntoShortPhrases(separators: separators)

        // If only one line, try to split it with "。"
        if lines.count == 1, let singleLine = lines.first {
            return singleLine.splitIntoShortPhrases(separators: ["。"])
        }

        return lines
    }

    /// Split a string into phrases using specified separators.
    /// Used to analyze the internal structure of classical Chinese text.
    /// - Parameters:
    ///   - separators: Array of separator strings, defaults to classical Chinese punctuation
    ///   - omittingEmptySubsequences: Whether to omit empty subsequences, default is false.
    /// - Returns: Array of non-empty phrases with whitespace trimmed
    func splitIntoShortPhrases(
        separators: [String] = ChineseMarker.Common.lineSeparators,
        omittingEmptySubsequences: Bool = false
    )
        -> [String] {
        var phrases = [self]
        for separator in separators {
            phrases = phrases.flatMap { $0.components(separatedBy: separator) }
        }

        phrases = phrases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        if omittingEmptySubsequences {
            phrases = phrases.filter { !$0.isEmpty }
        }

        return phrases
    }
}

extension String {
    /// Calculates a similarity score between the structural patterns of two lines of text.
    ///
    /// This includes both punctuation and non-punctuation characters. The score is computed
    /// based on character-by-character comparison, where:
    /// - Matching non-punctuation characters count as a match
    /// - Identical punctuation characters in the same positions also count as a match
    ///
    /// - Parameter text: The text line to compare against
    /// - Returns: A similarity score ranging from 0.0 to 1.0, where 1.0 indicates identical structure
    func structuralSimilarityScore(to text: String) -> Double {
        let minCount = min(count, text.count)
        guard minCount > 0 else { return 0 }

        var matchCount = 0
        let pairs = zip(prefix(minCount), text.prefix(minCount))

        for (char1, char2) in pairs {
            // If both characters are not punctuation, count as a match
            if !char1.isPunctuation, !char2.isPunctuation {
                matchCount += 1
            } else if char1.isPunctuation, char2.isPunctuation, char1 == char2 {
                // If both characters are punctuation, and they are the same, count as a match
                matchCount += 1
            }
        }

        let maxCount = max(count, text.count)

        return Double(matchCount) / Double(maxCount)
    }
}

// MARK: - Classical Chinese Detection

extension NSString {
    /// Detect if the text is classical Chinese
    public func isClassicalChinese() -> Bool {
        (self as String).isClassicalChinese
    }
}

extension String {
    /// Analyze if the string is classical Chinese based on linguistic features.
    /// This includes detecting classical poetry (格律诗), ci (词), and classical prose.
    /// - Returns: True if text is classical Chinese, false otherwise.
    var isClassicalChinese: Bool {
        let genreAnalyzer = ChineseGenreAnalyzer(text: self)
        return genreAnalyzer.detect().genre.isClassical
    }
}
