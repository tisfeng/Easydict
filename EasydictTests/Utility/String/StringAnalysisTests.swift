//
//  StringAnalysisTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import NaturalLanguage
import Testing

/// Tests for String analysis extensions
@Suite("String Analysis", .tags(.utilities, .unit))
struct StringAnalysisTests {
    @Test("Language detection", arguments: [
        ("Hello", NLLanguage.english),
        ("你好", .simplifiedChinese),
        ("こんにちは", .japanese),
        ("Bonjour", .french),
        ("", nil),
    ])
    func languageDetection(input: String, expected: NLLanguage?) {
        #expect(input.detectLanguage() == expected)
    }

    @Test("Word count with NLTokenizer")
    func wordCount() {
        #expect("hello world".wordCount == 2)
        #expect("The quick brown fox".wordCount == 4)
        #expect("Hello, world!".wordCount == 2)
        #expect("".wordCount == 0)
        #expect("こんにちは".wordCount == 1)
        #expect("你好世界".wordCount > 2)
    }

    @Test("Sentence count with NLTokenizer", arguments: [
        ("Hello world. How are you?", 2),
        ("This is sentence one. This is sentence two!", 2),
        ("Hello", 1),
        ("", 0),
        ("SingleSentence", 1),
    ])
    func sentenceCount(input: String, expected: Int) {
        #expect(input.sentenceCount == expected)
    }

    @Test("Words in text extraction")
    func wordsInText() {
        let englishWords = "Hello, world! This is a test.".wordsInText
        #expect(englishWords.count == 6)
        #expect(englishWords.contains("Hello") && englishWords.contains("world") && englishWords.contains("test"))

        let chineseWords = "你好，世界！".wordsInText
        #expect(chineseWords.count > 2)
        #expect(chineseWords.contains("你") && chineseWords.contains("世界"))
    }

    @Test("Word at character index", arguments: [
        (0, "Hello"),
        (6, "world"),
        (11, nil),
        (12, "test"),
        (-1, nil),
        (100, nil),
    ])
    func wordAtIndex(index: Int, expected: String?) {
        #expect("Hello world test".word(at: index) == expected)
        #expect("".word(at: 0) == nil)
    }

    @Test("Dictionary query detection", arguments: [
        ("hello", Language.english, 3, true),
        ("world", .english, 1, true),
        ("hel", .english, 2, true),
        ("hello world", .english, 3, false),
        ("supercalifragilisticexpialidocious", .english, 20, false),
        ("你好", .simplifiedChinese, 5, true),
        ("世界", .simplifiedChinese, 4, true),
        ("你好世界!!", .simplifiedChinese, 5, false),
    ])
    func dictionaryQueryDetection(text: String, language: Language, maxWordCount: Int, expected: Bool) {
        #expect(text.queryType(language: language, maxWordCount: maxWordCount).contains(.dictionary) == expected)
    }

    @Test("Sentence query detection", arguments: [
        ("Hello world, how are you today?", Language.english, true),
        ("This is a test", .english, true),
        ("SingleWord", .english, false),
        ("你好世界", .simplifiedChinese, false),
    ])
    func sentenceQueryDetection(text: String, language: Language, expected: Bool) {
        #expect(text.queryType(language: language, maxWordCount: 1).contains(.sentence) == expected)
    }

    @Test("Spelling check", arguments: [
        ("hello", true),
        ("world", true),
        ("helo", false),
        ("wrold", false),
        ("", true),
    ])
    func spellingCheck(word: String, expected: Bool) {
        #expect(word.isSpelledCorrectly == expected)
    }

    @Test("Spelling suggestions")
    func spellingSuggestions() {
        let suggestions = "helo".guessedWords
        #expect(suggestions?.contains("hello") == true)
        #expect(suggestions?.contains("heel") == true)
        #expect("hello".guessedWords == nil)
    }

    @Test("Tagged words in text")
    func taggedWordsInText() {
        let tags = "Hello world!".taggedWordsInText
        #expect(!tags.isEmpty)
        #expect(tags.allSatisfy { !$0.rawValue.isEmpty })
    }
}
