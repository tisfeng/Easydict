//
//  DictionaryEntry.swift
//  Easydict
//
//  Created by tisfeng on 2024/10/2.
//  Copyright © 2024 izual. All rights reserved.
//

import Foundation

// MARK: - DictionaryEntry

/// A structured dictionary result shared by queries, HTTP responses and the vocabulary notebook.
/// Keep absent sections distinct from empty arrays when reading or writing older records.
struct DictionaryEntry: Codable, Sendable {
    var phonetics: [WordPhonetic]?
    var parts: [WordPart]?
    var exchanges: [WordExchange]?
    var simpleWords: [SimpleWordEntry]?
    var tags: [String]?
    var etymology: String?
    var synonyms: [WordPart]?
    var antonyms: [WordPart]?
    var collocation: [WordPart]?
}

// MARK: - WordPhonetic

struct WordPhonetic: Codable, Equatable, Sendable {
    // MARK: Internal

    let word: String
    let language: TranslationLanguage
    var value: String?
    var speakURL: String?
    var accent: String?
    /// Localized accent labels belong to the current UI, never to the serialized payload.
    var name: String?

    // MARK: Private

    private enum CodingKeys: String, CodingKey {
        case word, language, value, speakURL, accent
    }
}

// MARK: - WordPart

struct WordPart: Codable, Sendable {
    // MARK: Lifecycle

    init(part: String?, means: [String]) {
        self.part = part.map(partAbbreviation)
        self.means = means
    }

    // MARK: Internal

    let part: String?
    let means: [String]
}

// MARK: - WordExchange

struct WordExchange: Codable, Sendable {
    let name: String
    let words: [String]
}

// MARK: - SimpleWordEntry

struct SimpleWordEntry: Codable, Sendable {
    // MARK: Lifecycle

    init(word: String, part: String? = nil, means: [String]?) {
        self.word = word
        self.part = part.map(partAbbreviation)
        self.means = means
    }

    // MARK: Internal

    let word: String
    let part: String?
    let means: [String]?
}

/// Converts a part-of-speech string to its abbreviated form.
private func partAbbreviation(_ part: String) -> String {
    guard !part.isEmpty else {
        return ""
    }

    let partOfSpeechMap: [(String, [String])] = [
        ("adj.", ["adjective", "形容词"]),
        ("adv.", ["adverb", "副词"]),
        ("v.", ["verb", "动词"]),
        ("linkv.", ["linkv", "linking verb", "系动词"]),
        ("auxv.", ["auxv", "auxiliary verb", "助动词"]),
        ("modalv.", ["modalv", "modal verb", "情态动词"]),
        ("n.", ["noun", "名词"]),
        ("pron.", ["pronoun", "代词"]),
        ("prep.", ["preposition", "介词"]),
        ("conj.", ["conjunction", "连词"]),
        ("int.", ["int", "感叹词"]),
        ("interj.", ["interjection", "感叹词"]),
        ("det.", ["determinative", "限定词"]),
        ("art.", ["article", "冠词"]),
        ("abbr.", ["abbreviation", "缩写"]),
        ("inf.", ["infinitive", "不定词"]),
        ("part.", ["participle", "分词"]),
        ("num.", ["numeral", "数词"]),
        ("Web", ["Web", "网络"]),
    ]

    for (abbreviation, values) in partOfSpeechMap {
        if values.contains(part) {
            return abbreviation
        }

        if values.contains(where: { $0.hasPrefix(part) }) {
            return abbreviation
        }
    }

    if part.isEnglishWord {
        return "\(part)."
    }

    return part
}
