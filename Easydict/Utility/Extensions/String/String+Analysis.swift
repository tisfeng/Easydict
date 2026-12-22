//
//  String+Analysis.swift
//  Easydict
//
//  Created by Claude on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation
import NaturalLanguage

// MARK: - Query Type Analysis

extension String {
    /// Determine query type based on language and word count constraints

    func queryType(language: TranslationLanguage, maxWordCount: Int) -> QueryTextType {
        if shouldQueryDictionary(withLanguage: language, maxWordCount: maxWordCount) {
            return .dictionary
        }

        if shouldQuerySentence(withLanguage: language), language == .english {
            return .sentence
        }

        return .translation
    }

    /// Check if text should be queried as dictionary entry

    func shouldQueryDictionary(withLanguage language: TranslationLanguage, maxWordCount: Int) -> Bool {
        // Check if language is Chinese based
        let chineseLanguages: Set<TranslationLanguage> = [
            .simplifiedChinese, .traditionalChinese, .classicalChinese,
        ]

        if chineseLanguages.contains(language) {
            // For Chinese, use word count from tokenizer
            // but restrict by character count as well
            guard count <= maxWordCount else { return false }
            return isChineseWord || isChinesePhrase
        }

        if language == .english {
            // For English, check both length and word count
            guard count <= Self.englishWordMaxLength else { return false }
            let words = wordCount
            return words == 1
        }

        return false
    }

    /// Check if text should be queried as sentence

    func shouldQuerySentence(withLanguage language: TranslationLanguage) -> Bool {
        // Single words should never query sentence
        guard wordCount > 1 || hasEndPunctuationSuffix else { return false }
        // Don't query dictionary for this text
        guard !shouldQueryDictionary(withLanguage: language, maxWordCount: 1) else { return false }
        return true
    }
}

// MARK: - Spelling Check

extension String {
    /// Check if word is spelled correctly

    var isSpelledCorrectly: Bool {
        isSpelledCorrectly(language: nil)
    }

    /// Check if word is spelled correctly with specified language

    func isSpelledCorrectly(language: String?) -> Bool {
        let spellChecker = NSSpellChecker.shared
        let checkLanguage = language ?? spellChecker.language()

        let misspelledRange = spellChecker.checkSpelling(
            of: self,
            startingAt: 0,
            language: checkLanguage,
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )

        return misspelledRange.location == NSNotFound
    }

    /// Get suggested corrections for misspelled words

    var guessedWords: [String]? {
        guessedWords(language: nil)
    }

    /// Get suggested corrections for misspelled words with specified language

    func guessedWords(language: String?) -> [String]? {
        // Only return suggestions if the word is misspelled
        guard !isSpelledCorrectly(language: language) else { return nil }

        let spellChecker = NSSpellChecker.shared
        let checkLanguage = language ?? spellChecker.language()

        let wordRange = NSRange(location: 0, length: count)

        return spellChecker.guesses(
            forWordRange: wordRange,
            in: self,
            language: checkLanguage,
            inSpellDocumentWithTag: 0
        )
    }
}

// MARK: - Advanced Text Analysis

extension String {
    /// Get lexical tags for words in text
    var taggedWordsInText: [NLTag] {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = self

        let range = startIndex ..< endIndex
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace]

        return tagger.tags(in: range, unit: .word, scheme: .lexicalClass, options: options)
            .compactMap { $0.0 }
    }
}
