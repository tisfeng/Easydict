//
//  DictionaryEntryTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("Dictionary entry serialization", .tags(.unit))
struct DictionaryEntryTests {
    @Test("HTTP and vocabulary payloads keep language IDs and omit view-only fields")
    func payload() throws {
        let phonetic = EZWordPhonetic()
        phonetic.word = "good"
        phonetic.language = .english
        phonetic.name = "US"
        let simpleWord = EZTranslateSimpleWord()
        simpleWord.word = "good"
        simpleWord.means = ["好", "善"]
        simpleWord.showPartMeans = true
        let word = EZTranslateWordResult()
        word.phonetics = [phonetic]
        word.simpleWords = [simpleWord]
        word.synonyms = []

        let encoded = try JSONEncoder().encode(DictionaryEntry(wordResult: word))
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let phonetics = try #require(json["phonetics"] as? [[String: String]])
        #expect(phonetics == [["word": "good", "language": Language.english.rawValue]])
        let words = try #require(json["simpleWords"] as? [[String: Any]])
        #expect(Set(words[0].keys) == ["word", "means"])
        #expect(words[0]["means"] as? [String] == ["好", "善"])
        #expect((json["synonyms"] as? [Any])?.isEmpty == true)
        #expect(json["antonyms"] == nil)
    }
}
