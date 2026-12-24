//
//  ChineseGenreAnalyzer+Classification.swift
//  Easydict
//
//  Created by tisfeng on 2025/4/2.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

extension ChineseGenreAnalyzer {
    /// Detect if the text is Chinese classical Lyrics (词)
    func isClassicalLyrics(_ analysis: TextAnalysis) -> Bool {
        logInfo("\n----- Classical Lyrics Detection -----")

        // Check if we have a valid tune pattern from title
        if let title = analysis.metadata?.title,
           let pattern = hasCiTunePattern(in: title) {
            logInfo("Found Ci tune pattern: \(pattern.pattern)")

            if matchesCiTuneCharacterCounts(analysis, tunePattern: pattern) {
                logInfo("✅ Lyrics, character count matches tune pattern")
                return true
            }
        }

        let hasCiFormat =
            analysis.phraseInfo.parallelRatio > 0.8 && analysis.phraseInfo.averageLength < 7
        if hasCiFormat {
            logInfo("✅ Lyrics, has Ci format with parallel structure and average length < 7")
            return true
        }

        return false
    }

    /// Check if text contains Ci tune pattern in title
    /// - Parameter title: Optional title text to check
    /// - Returns: Tuple of (pattern, [expectedCount]) if found, nil otherwise
    func hasCiTunePattern(in title: String?) -> (pattern: String, count: [Int])? {
        guard let title = title,
              let pattern = ChineseMarker.LyricPoetry.tunePatterns.first(where: {
                  title.contains($0.key)
              })
        else { return nil }

        return (pattern.key, pattern.value)
    }

    /// Check if content matches expected character count for ci tune pattern
    /// - Parameters:
    ///   - analysis: ChineseAnalysis object containing analysis results
    ///   - tunePattern: Tuple containing the tune pattern and expected count
    /// - Returns: True if character count matches within tolerance
    func matchesCiTuneCharacterCounts(
        _ analysis: TextAnalysis,
        tunePattern: (pattern: String, count: [Int])
    )
        -> Bool {
        let (pattern, expectedCounts) = tunePattern
        let charCount = analysis.textInfo.characterCount

        logInfo("Tune pattern '\(pattern)' expects \(expectedCounts) chars")
        logInfo("Content has \(charCount) chars")

        let matchesCount = expectedCounts.contains(charCount)
        logInfo("Character count matches: \(matchesCount ? "✅" : "❌")")

        return matchesCount
    }
}

extension ChineseGenreAnalyzer {
    /// Detect if the text is Chinese classical Poetry
    func isClassicalPoetry(_ analysis: TextAnalysis) -> Bool {
        logInfo("\n----- Classical Poetry Detection -----")

        // Check poetry format characteristics
        let hasStandardLength = analysis.phraseInfo.phrases.allSatisfy { phrase in
            let len = phrase.filter { !$0.isWhitespace && !$0.isPunctuation }.count
            return len == 5 || len == 7 // 五言或七言
        }

        let hasUniformLength = analysis.phraseInfo.isUniformLength
        let hasStrongParallel = analysis.phraseInfo.parallelRatio >= 0.7
        let isPoetry = hasStandardLength && (hasUniformLength || hasStrongParallel)
        logInfo("Classical Poetry Detection: \(isPoetry ? "✅ Poetry" : "❌ Not Poetry")")

        return isPoetry
    }
}

extension ChineseGenreAnalyzer {
    ///  Detect if the text is classical Prose.
    func isClassicalProse(_ analysis: TextAnalysis) -> Bool {
        logInfo("\n ------ detecting classical prose ------")

        let averageLength = analysis.phraseInfo.averageLength
        let phraseCount = analysis.phraseInfo.phrases.count
        let maxLength = analysis.phraseInfo.maxLength
        let hasZeroModernRatio = analysis.lingInfo.hasZeroModernRatio()
        let hasLowModernRatio = analysis.lingInfo.hasLowModernRatio()

        // Prose case: 烂游胜赏，高低灯火，鼎沸笙箫。一年三百六十日，愿长似今宵。
        if averageLength < 5, maxLength < 8, hasZeroModernRatio {
            logInfo(
                "✅ Prose, phrase average length < 5, max length < 8, and modern Chinese ratio is 0."
            )
            return true
        }

        if phraseCount >= 8, averageLength < 9, hasLowModernRatio {
            logInfo("✅ Prose, phrase count >= 8, average length < 9, and has low modern ratio.")
            return true
        }

        logInfo("❌ No classical Chinese prose detected.")

        return false
    }
}
