//
//  String+Word.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation
import NaturalLanguage

// MARK: - Character Detection

extension String {
    /// Maximum English word length for dictionary lookup
    static let englishWordMaxLength = 20

    /// Get the first word of the string
    var firstWord: String {
        components(separatedBy: " ").first ?? ""
    }

    /// Get the last word of the string
    var lastWord: String {
        components(separatedBy: " ").last ?? ""
    }

    /// Get the first character of the string
    var firstChar: Character? {
        first
    }

    /// Get the last character of the string
    var lastChar: Character? {
        last
    }

    /// Check if the first word is a point character
    var isPointFirstWord: Bool {
        let firstWord = firstWord
        return Self.pointCharacters.contains(firstWord)
    }

    /// Check if the first word is a dash character
    var isDashFirstWord: Bool {
        let firstWord = firstWord
        return Self.dashCharacters.contains(firstWord)
    }

    /// Check if the first word represents a number
    var isNumberFirstWord: Bool {
        let firstWord = firstWord

        // Check if the first word contains a dot
        if firstWord.contains(".") {
            let number = firstWord.components(separatedBy: ".").first ?? ""
            return number.isNumbers
        }

        return false
    }

    /// Check if the first word indicates a list type (point, dash, or number)
    var isListTypeFirstWord: Bool {
        isPointFirstWord || isDashFirstWord || isNumberFirstWord
    }
}

// MARK: - Text Type Detection

extension String {
    /// Check if the text is English word
    var isEnglishWord: Bool {
        isEnglishWordWithMaxLength(Self.englishWordMaxLength)
    }

    /// Check if the text should be treated as an English word for the given language context
    func isEnglishWord(withLanguage language: TranslationLanguage) -> Bool {
        guard language == .english else { return false }
        return isEnglishWord
    }

    /// Check if the text is English word with maximum length constraint
    func isEnglishWordWithMaxLength(_ maxLength: Int) -> Bool {
        let text = tryToRemoveQuotes()
        guard text.count <= maxLength else { return false }

        let pattern = "^[a-zA-Z]+$"
        return range(of: pattern, options: .regularExpression) != nil
    }

    /// Check if the text is English phrase
    var isEnglishPhrase: Bool {
        let text = replacingOccurrences(of: " ", with: "")
        let isEnglishPhraseLength = text.isEnglishWordWithMaxLength(Self.englishWordMaxLength * 2)
        let isPhraseWordCount = wordCount == 2
        return isEnglishPhraseLength && isPhraseWordCount
    }

    /// Check if the text is a single word
    var isWord: Bool {
        let text = tryToRemoveQuotes()
        guard text.count <= Self.englishWordMaxLength else { return false }
        return wordCount == 1
    }

    /// Check if the text is a single word (simple version)
    var isSingleWord: Bool {
        !isEmpty && components(separatedBy: " ").count == 1
    }

    /// Check if the text is Chinese word
    var isChineseWord: Bool {
        let text = tryToRemoveQuotes()
        guard text.count <= 4 else { return false }
        return isChineseText
    }

    /// Check if the text is Chinese phrase
    var isChinesePhrase: Bool {
        let text = tryToRemoveQuotes()
        guard text.count <= 5 else { return false }
        return isChineseText
    }

    /// Check if the text contains only Chinese characters
    var isChineseText: Bool {
        let pattern = "^[\\u4e00-\\u9fa5]+$"
        return range(of: pattern, options: .regularExpression) != nil
    }

    /// Check if the text contains only numbers
    var isNumbers: Bool {
        guard !isEmpty else { return false }
        return unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
    }
}

// MARK: - Japanese Word Detection

extension String {
    /// Short Japanese expressions may span multiple tokens.
    ///
    /// Japanese has no word boundaries and `NLTokenizer` splits compound words
    /// (見つめ直す → 見つめ / 直す), so a character limit is used instead of a
    /// word count, see `isJapaneseWord`.
    private static let japaneseWordMaxLength = 8

    /// Japanese case and topic particles. A short text whose tokens include one
    /// of these is a clause (彼は来た), not a dictionary word.
    private static let japaneseParticles: Set<String> = [
        "は", "が", "を", "に", "へ", "で", "と", "も", "から", "まで", "より",
    ]

    /// Endings that close a Japanese sentence: a copula (私は学生です, お元気ですか,
    /// 学生でした), or a request (見てください), or a polite verb with a final particle (行きますか).
    /// A polite verb on its own (行きます) is not matched, because it is a single
    /// conjugated word and dictionary lookup resolves it to its dictionary form.
    /// A bare copula needs preceding text to close a clause. Keep negative past verbs
    /// (行きませんでした) available for lookup unless a final particle follows (しませんでしたか).
    private static let japaneseSentenceEndingPattern =
        "[てで]ください$|.(です|でしょう|(?<!ません)でした)$"
            + "|(です|でした|でしょう|ます|ました|ません|ましょう|ください)[かねよ]+$"

    /// Allow letters and digits in mixed headwords such as Tシャツ and 3次元,
    /// but require at least one Japanese character.
    ///
    /// Explicit code point ranges are used instead of `\p{Hiragana}` etc.,
    /// because on macOS the script properties also match CJK punctuation
    /// such as 。, which would let sentences through.
    var isJapaneseText: Bool {
        let pattern = "^(?![a-zA-Z0-9]+$)[a-zA-Z0-9"
            + "\\u3005-\\u3007" // 々 〆 〇
            + "\\u3041-\\u3096\\u3099-\\u309F" // Hiragana
            + "\\u30A1-\\u30FA\\u30FC-\\u30FF" // Katakana, excluding the middle dot ・
            + "\\uFF66-\\uFF9F" // Halfwidth Katakana
            + "\\u3400-\\u4DBF\\u4E00-\\u9FFF\\uF900-\\uFAFF" // CJK ideographs
            + "\\U00020000-\\U0003134F" // CJK ideographs extension B and later
            + "]+$"
        return range(of: pattern, options: .regularExpression) != nil
    }

    /// Check if the text reads as a Japanese clause rather than a single word:
    /// it closes with a sentence ending (私は学生です, お元気ですか, 行きますか), or
    /// it tokenizes into several words that include a case or topic particle
    /// (彼は来た, 東京に行きます). Single conjugated words (行きます, 見つめた),
    /// compound words and set phrases without particles (見つめ直す, お疲れ様)
    /// do not match.
    var isJapaneseSentenceLike: Bool {
        if range(of: Self.japaneseSentenceEndingPattern, options: .regularExpression) != nil {
            return true
        }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = self
        tokenizer.setLanguage(.japanese)
        var tokenCount = 0
        var hasParticle = false
        tokenizer.enumerateTokens(in: startIndex ..< endIndex) { range, _ in
            tokenCount += 1
            hasParticle = hasParticle || Self.japaneseParticles.contains(String(self[range]))
            return tokenCount < 3 || !hasParticle
        }
        return tokenCount >= 3 && hasParticle
    }

    /// Check if the text is a Japanese word or short phrase for dictionary
    /// lookup, e.g. 見つめる, 見つめ直す, お疲れ様. Conjugated forms such as
    /// 見つめた are accepted so that dictionary services can resolve them to
    /// the dictionary form. Short unpunctuated sentences (私は学生です) are
    /// rejected so they can go to sentence analysis instead.
    var isJapaneseWord: Bool {
        let text = tryToRemoveQuotes()
        guard text.isJapaneseText else { return false }
        if text.count > Self.japaneseWordMaxLength {
            // Long loanwords such as コミュニケーション can still be a single token.
            return text.range(of: "^[ァ-ヺーｦ-ﾟ]+$", options: .regularExpression) != nil
                && text.wordCount == 1
        }
        return !text.isJapaneseSentenceLike
    }
}

// MARK: - Word and Sentence Count

extension String {
    /// Count the number of words in the text using NLTokenizer
    var wordCount: Int {
        guard !isEmpty else { return 0 }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = self

        // Set language for better tokenization
        if isChineseText {
            tokenizer.setLanguage(.simplifiedChinese)
        }

        var count = 0
        tokenizer.enumerateTokens(in: startIndex ..< endIndex) { tokenRange, _ in
            let token = String(self[tokenRange])
            // Skip whitespace and punctuation
            if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               token.rangeOfCharacter(from: .punctuationCharacters) == nil {
                count += 1
            }
            return true
        }
        return count
    }

    /// Count the number of sentences in the text using NLTokenizer
    var sentenceCount: Int {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = self
        var count = 0
        tokenizer.enumerateTokens(in: startIndex ..< endIndex) { _, _ in
            count += 1
            return true
        }
        return count
    }

    /// Get the word at the specified character index using NLTokenizer
    func word(at characterIndex: Int) -> String? {
        guard !isEmpty else { return nil }
        guard characterIndex >= 0, characterIndex < count else { return nil }

        let stringIndex = index(startIndex, offsetBy: characterIndex)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = self

        let tokenRange = tokenizer.tokenRange(at: stringIndex)
        guard tokenRange.lowerBound < tokenRange.upperBound else { return nil }

        let word = String(self[tokenRange])
        // Skip if it's just punctuation or whitespace
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .punctuationCharacters) == nil else {
            return nil
        }

        return word
    }
}
