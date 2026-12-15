//
//  DictionaryEntry.swift
//  Easydict
//
//  Created by tisfeng on 2024/10/2.
//  Copyright © 2024 izual. All rights reserved.
//

import Foundation

// MARK: - DictionaryEntry

/// Dictionary Word Entry
struct DictionaryEntry: Codable {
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

struct WordPhonetic: Codable {
    var word: String
    var language: String
    var value: String? // 此语种对应的音标值，例如 [ɡʊd]
    var speakURL: String?
    var accent: String? // 口音，us, uk
}

// MARK: - WordPart

struct WordPart: Codable {
    var part: String? // 单词属性，例如 'n.'、'vi.' 等
    var means: [String] // 此单词属性下单词的释义，可能有多个
}

// MARK: - WordExchange

struct WordExchange: Codable {
    var name: String // 形式的名字，例如 "过去式"、"复数" 等
    var words: [String] // 对应形式的单词，可能有多个
}

// MARK: - SimpleWordEntry

struct SimpleWordEntry: Codable {
    var part: String? // 单词或短语属性，例如 "adj."、"adv." 等
    var word: String // 单词或短语
    var means: [String]? // 单词或短语意思
}

// MARK: - DictionaryEntry + Mapping

extension DictionaryEntry {
    /// The HTTP response and vocabulary notebook share this wire format. Keep UI-only
    /// fields out of both, and preserve the distinction between missing and empty arrays.
    init?(wordResult: EZTranslateWordResult?) {
        guard let wordResult else { return nil }
        func parts(_ values: [EZTranslatePart]?) -> [WordPart]? {
            values?.map { WordPart(part: $0.part, means: $0.means) }
        }

        self.init(
            phonetics: wordResult.phonetics?.map {
                WordPhonetic(
                    word: $0.word,
                    language: $0.language.rawValue,
                    value: $0.value,
                    speakURL: $0.speakURL,
                    accent: $0.accent
                )
            },
            parts: parts(wordResult.parts),
            exchanges: wordResult.exchanges?.map { WordExchange(name: $0.name, words: $0.words) },
            simpleWords: wordResult.simpleWords?.map { SimpleWordEntry(part: $0.part, word: $0.word, means: $0.means) },
            tags: wordResult.tags,
            etymology: wordResult.etymology,
            synonyms: parts(wordResult.synonyms),
            antonyms: parts(wordResult.antonyms),
            collocation: parts(wordResult.collocation)
        )
    }
}
