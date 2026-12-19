//
//  String+HandleInputText.swift
//  Easydict
//
//  Created by tisfeng on 2023/10/12.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - String Input Text Handling

extension String {
    /// Split code text by snake case and camel case, then filter empty parts
    func splitCodeText() -> String {
        var queryText = splitSnakeCaseText()
        queryText = queryText.splitCamelCaseText()

        // Filter empty text parts
        let texts = queryText.components(separatedBy: " ")
        let nonEmptyTexts = texts.filter { !$0.isEmpty }
        queryText = nonEmptyTexts.joined(separator: " ")

        return queryText
    }

    /// Try to remove quotes from string
    func tryToRemoveQuotes() -> String {
        tryRemovingQuotes
    }

    /// Remove comment symbol prefix
    func removeCommentSymbolPrefix() -> String {
        let pattern = #"^\s*(//+|#+|\*+)\s*"#
        return replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    /// Remove comment symbols from text
    func removeCommentSymbols() -> String {
        let pattern = "(^|\\s)(\\/\\/|#)(\\s|$)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return self
        }
        return regex.stringByReplacingMatches(
            in: self,
            options: [],
            range: NSRange(startIndex..., in: self),
            withTemplate: "$1"
        ).trimmingCharacters(in: .whitespaces)
    }

    /// Remove comment block symbols (/* */) and join texts intelligently
    func removingCommentBlockSymbols() -> String {
        guard allLineStartsWithCommentSymbol() else {
            return removeCommentBlockSymbolsInline()
        }

        return removeCommentSymbolPrefixAndJoinTexts(self)
    }

    /// Check if all lines start with comment symbols (#, //, *)
    func allLineStartsWithCommentSymbol() -> Bool {
        let lines = components(separatedBy: .newlines)
        return lines.allSatisfy { startsWithCommentSymbol($0) }
    }

    /// Segment English text to words
    func segmentWords() -> String {
        var queryText = self

        // If text is a single English word, don't split it
        if isSingleWord {
            let isEnglishWord = AppleDictionary.shared.queryDictionary(
                forText: queryText, language: .english
            )
            if !isEnglishWord {
                if hasQuotesPair {
                    queryText = queryText.tryToRemoveQuotes()
                } else {
                    queryText = queryText.splitCodeText()
                }
            }
        }

        return queryText
    }

    /// Remove the excerpt copyright notice from Books.app selection text.
    func removeBooksExcerptInfo() -> String {
        guard MyConfiguration.shared.enableRemoveBooksExcerptInfo else {
            return self
        }

        let frontmostBundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard frontmostBundleIdentifier == AppBundleIDs.books else {
            return self
        }

        return extractBooksExcerptContent() ?? self
    }

    // MARK: - Books Excerpt Parsing

    private func extractBooksExcerptContent() -> String? {
        // Books wraps the excerpt in curly quotes and appends a copyright notice.
        // The Chinese notice wording has changed over time, so only the wording
        // shared by both simplified and traditional Chinese is required.
        // Captures are lazy so the shortest excerpt is kept when the text holds
        // more than one quoted block; the notice is anchored to the end of the
        // text so that the lazy match cannot stop early.
        //
        // English: “...” Excerpt From <book> This material may be protected by copyright.
        // Chinese: “...” 摘录来自 <book> 此内容可能受版权保护。
        //          (older) “...” 摘 <book> 此材料受版权保护。
        let enRegex =
            #/^“(.+?)”\s+Excerpt From.+?This material may be protected by copyright\.\s*$/#
                .dotMatchesNewlines()

        let zhRegex =
            #/^“(.+?)”\s+摘.+?版[权權]保[护護]。\s*$/#
                .dotMatchesNewlines()

        let regexes: [Regex<(Substring, Substring)>] = [
            enRegex,
            zhRegex,
        ]

        for regex in regexes {
            if let match = firstMatch(of: regex) {
                return String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return nil
    }

    /// Handle input text with configuration settings
    func handlingInputText() -> String {
        guard !isEmpty else { return self }

        var queryText = self

        // Apply automatic word segmentation
        if MyConfiguration.shared.automaticWordSegmentation {
            queryText = queryText.segmentWords()
        }

        // Remove comment blocks if enabled
        if MyConfiguration.shared.automaticallyRemoveCodeCommentSymbols {
            queryText = queryText.removingCommentBlockSymbols()
        }

        // Replace newlines with whitespace if enabled
        if MyConfiguration.shared.replaceNewlineWithSpace {
            queryText = queryText.replacingNewlinesWithWhitespace()
        }

        return queryText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Private

    private static let commentSymbolPrefixPattern = #"^\s*(//+|#+|\*+)"#

    /// Remove comment block symbols inline (/* ... */)
    private func removeCommentBlockSymbolsInline() -> String {
        var mutableSelf = self

        let pattern = #"/\*+(.*?)\*+/"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: .dotMatchesLineSeparators
        )
        else {
            return self
        }

        let matches = regex.matches(
            in: mutableSelf,
            range: NSRange(mutableSelf.startIndex..., in: mutableSelf)
        )

        // Process matches in reverse order to preserve indices
        for match in matches.reversed() {
            guard let contentRange = Range(match.range(at: 1), in: mutableSelf),
                  let fullRange = Range(match.range, in: mutableSelf)
            else {
                continue
            }

            let content = String(mutableSelf[contentRange]).trimmingCharacters(in: .whitespaces)
            let modifiedText = removeCommentSymbolPrefixAndJoinTexts(content)
            mutableSelf.replaceSubrange(fullRange, with: modifiedText)
        }

        return mutableSelf
    }

    /// Remove comment symbols and join texts with intelligent spacing
    private func removeCommentSymbolPrefixAndJoinTexts(_ content: String) -> String {
        let lines = content.components(separatedBy: .newlines)

        // Calculate text widths for layout analysis
        let widths = textsWidths(lines)

        // Get maximum width for layout calculations
        guard let maxWidthValue = widths.max() else { return content }
        let maxWidthIndex = widths.firstIndex(of: maxWidthValue) ?? 0
        let lineAtMaxWidth = lines[maxWidthIndex]

        guard !lineAtMaxWidth.isEmpty else { return content }

        // Calculate average character width
        let singleAlphabetWidth = maxWidthValue / CGFloat(lineAtMaxWidth.count)

        // Determine if language uses spaces between words
        let detectedLanguage = AppleService.shared.detectTextSync(content)
        let isEnglishTypeLanguage = detectedLanguage.requiresWordSpacing
        let alphabetCount: CGFloat = isEnglishTypeLanguage ? 15 : 1.5

        var modifiedBlockText = ""

        for (index, line) in lines.enumerated() {
            // Remove comment prefixes
            let newText = line.replacingOccurrences(
                of: Self.commentSymbolPrefixPattern,
                with: "",
                options: .regularExpression,
                range: nil
            )

            if index > 0 {
                let threshold = alphabetCount * singleAlphabetWidth
                let isPrevLineLongText = maxWidthValue - widths[index - 1] <= threshold
                let isPrevLineEnd = lines[index - 1].hasEndPunctuationSuffix
                let newTrimmedText = newText.trimmingCharacters(in: .whitespaces)

                if !newTrimmedText.isEmpty, isPrevLineLongText, !isPrevLineEnd {
                    let wordConnector = isEnglishTypeLanguage ? " " : ""
                    modifiedBlockText += "\(wordConnector)\(newTrimmedText)"
                } else {
                    modifiedBlockText += "\n\(newText)"
                }
            } else {
                modifiedBlockText = newText
            }
        }

        return modifiedBlockText
    }

    /// Check if string starts with comment symbol
    private func startsWithCommentSymbol(_ line: String) -> Bool {
        line.range(of: Self.commentSymbolPrefixPattern, options: .regularExpression) != nil
    }

    /// Calculate widths for an array of texts using system font
    private func textsWidths(_ texts: [String]) -> [CGFloat] {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        return texts.map { $0.width(with: font) }
    }
}
