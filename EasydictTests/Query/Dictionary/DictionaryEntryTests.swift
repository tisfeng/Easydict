//
//  DictionaryEntryTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("Dictionary entry serialization", .tags(.unit))
struct DictionaryEntryTests {
    @Test("HTTP and vocabulary payloads keep language IDs and omit view-only fields")
    func payload() throws {
        let entry = DictionaryEntry(
            phonetics: [WordPhonetic(word: "good", language: .english, name: "US")],
            simpleWords: [SimpleWordEntry(word: "good", means: ["好", "善"])],
            synonyms: []
        )
        let encoded = try JSONEncoder().encode(entry)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let phonetics = try #require(json["phonetics"] as? [[String: String]])
        #expect(phonetics == [["word": "good", "language": TranslationLanguage.english.rawValue]])
        let words = try #require(json["simpleWords"] as? [[String: Any]])
        #expect(Set(words[0].keys) == ["word", "means"])
        #expect(words[0]["means"] as? [String] == ["好", "善"])
        #expect((json["synonyms"] as? [Any])?.isEmpty == true)
        #expect(json["antonyms"] == nil)

        let restored = try JSONDecoder().decode(DictionaryEntry.self, from: encoded)
        #expect(restored.phonetics?.first?.language == .english)
        #expect(restored.phonetics?.first?.name == nil)
    }
}
