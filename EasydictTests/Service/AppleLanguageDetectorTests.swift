//
//  AppleLanguageDetectorTests.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/4.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import NaturalLanguage
import Testing

// MARK: - AppleLanguageDetectorTests

/// Tests for Apple Language Detection with intelligent corrections
@Suite("Apple Language Detector", .tags(.apple, .unit))
struct AppleLanguageDetectorTests {
    // MARK: Internal

    @Test("Stops mixed-script detection after one secondary pass")
    func boundsMixedScriptDetection() {
        let detector = LanguageDetectorStub(probabilities: [[.english: 1], [.english: 1]])

        #expect(detector.detectLanguage(text: "hi 中文") == .english)
        #expect(detector.inputs == ["hi 中文", "中文"])
    }

    @Test("Detects pure languages, short texts, numbers, symbols, and empty inputs")
    func detectsPureAndEdgeInputs() {
        let cases: [(String, TranslationLanguage)] = [
            // English & short words
            ("Hello, how are you today?", .english),
            ("apple", .english),
            ("hello", .english),
            ("hi", .english),
            ("supercalifragilisticexpialidocious", .english),
            // Chinese (Simplified & Traditional)
            ("你好，世界！", .simplifiedChinese),
            ("今天温度是25度，很舒服。", .simplifiedChinese),
            ("繁體中文測試內容", .traditionalChinese),
            // Japanese & Korean
            ("こんにちは、世界！", .japanese),
            ("コンピュータで日本語を入力する", .japanese),
            ("안녕하세요, 세계!", .korean),
            ("감사합니다.", .korean),
            // European languages
            ("Bonjour, comment allez-vous?", .french),
            ("Hola, ¿cómo estás?", .spanish),
            ("Bon dia, com estàs?", .catalan),
            ("Guten Tag, wie geht es Ihnen?", .german),
            ("Ciao, come stai?", .italian),
            ("Olá, como você está?", .portuguese),
            // Numbers, symbols & whitespace
            ("123456", .english),
            ("$10.99", .english),
            ("€15.50", .english),
            ("😀😃😄😁😆😅😂🤣", .english),
            ("!@#$%^&*()_+-=[]{}|;':\",./<>?", .english),
            ("Hello! 😀👍🎉", .english),
            ("你好！😀👍🎉", .simplifiedChinese),
            ("aaaaaaa", .english),
            ("", .auto),
            ("   ", .auto),
            ("\n\t  ", .auto),
        ]
        for (text, expected) in cases {
            #expect(detector.detectLanguage(text: text) == expected, "Failed for '\(text)'")
        }
        for char in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ" {
            #expect(detector.detectLanguage(text: String(char)) == .english)
        }
    }

    @Test("Detects mixed-script, technical, URL, and social inputs")
    func detectsMixedScriptInputs() {
        let cases: [(String, TranslationLanguage)] = [
            ("苹果apple", .simplifiedChinese),
            ("Hello 你好", .simplifiedChinese),
            ("欢迎使用 Easydict翻译软件!", .simplifiedChinese),
            ("访问网站: https://easydict.app 了解更多信息.", .simplifiedChinese),
            ("价格: 免费版0.00元; 专业版 99.99 元.", .simplifiedChinese),
            ("This is a long English sentence with one 中文 word", .english),
            ("Welcome to our application, 欢迎使用", .simplifiedChinese),
            ("こんにちは Hello world", .japanese),
            ("Hello こんにちは", .japanese),
            ("안녕하세요 Hello world", .korean),
            ("Hello 안녕하세요", .korean),
            ("func detectLanguage(text: String) -> Language { return .english }", .english),
            ("使用 Apple 的 NaturalLanguage 框架调用 detectLanguage(text:) 方法。", .simplifiedChinese),
            ("Just had the best coffee ☕️ #coffee #morning", .english),
            ("Love this app! 很棒的应用 👍", .simplifiedChinese),
            ("Visit https://example.com for more info", .english),
            ("联系我们: support@example.com", .simplifiedChinese),
        ]
        for (text, expected) in cases {
            #expect(detector.detectLanguage(text: text) == expected, "Failed for '\(text)'")
        }
    }

    @Test("Prevents Turkish and Portuguese misdetection while preserving true positives")
    func preventsMisdetection() {
        for englishWord in ["apple", "table", "simple", "people", "little", "possible"] {
            #expect(detector.detectLanguage(text: englishWord) == .english)
        }
        #expect(detector.detectLanguage(text: "Merhaba, nasılsın? Bu güzel bir gün.") == .turkish)
        #expect(detector.detectLanguage(text: "Olá, como você está? Este é um belo dia.") == .portuguese)
        #expect(detector.detectLanguage(text: "Hola, ¿cómo estás hoy?") == .spanish)
        #expect(detector.detectLanguage(text: "Bon dia, com estàs avui?") == .catalan)
        #expect(detector.detectLanguage(text: "Buenos días, esta es una prueba en español.") == .spanish)
    }

    @Test("Intelligent Chinese Simplified vs Traditional detection", arguments: [
        ("很棒", TranslationLanguage.simplifiedChinese),
        ("苹果", .simplifiedChinese),
        ("电脑", .simplifiedChinese),
        ("软件", .simplifiedChinese),
        ("门", .simplifiedChinese),
        ("很好", .simplifiedChinese),
        ("開門", .traditionalChinese),
        ("電腦", .traditionalChinese),
        ("軟體", .traditionalChinese),
        ("門", .traditionalChinese),
        ("苹果apple很棒", .simplifiedChinese),
        ("開門apple", .traditionalChinese),
        ("這個軟體真的很好用", .traditionalChinese),
    ])
    func intelligentChineseTypeDetection(text: String, expected: TranslationLanguage) {
        #expect(detector.detectLanguage(text: text) == expected)
    }

    @Test("Detailed Language Probabilities")
    func testDetailedLanguageProbabilities() {
        let englishProbabilities = detector.detectLanguageDict(text: "Hello, world!")
        #expect(!englishProbabilities.isEmpty)
        if let englishProb = englishProbabilities[.english] {
            #expect(englishProb > 0.5)
        }

        let chineseProbabilities = detector.detectLanguageDict(text: "你好，世界！")
        #expect(chineseProbabilities.contains { $0.key == .simplifiedChinese && $0.value > 0.5 })
        let clearChineseText = "这是一个非常清晰的中文句子，没有任何其他语言的干扰"
        #expect(detector.detectLanguageDict(text: clearChineseText)
            .contains { $0.key == .simplifiedChinese && $0.value > 0.8 })
        #expect(detector.detectLanguage(text: clearChineseText) == .simplifiedChinese)
    }

    @Test("Catalan Language Code Mapping")
    func testCatalanLanguageCodeMapping() {
        #expect(TranslationLanguage.language(fromCode: "ca") == .catalan)
        #expect(AppleLanguageMapper.shared.languageCode(for: .catalan) == "ca")
        #expect(GoogleService().languageCode(for: .catalan) == "ca")
        #expect(GoogleService().language(fromCode: "ca") == .catalan)
        #expect(BingService().languageCode(forLanguage: .catalan) == "ca")
        #expect(BaiduService().languageCode(forLanguage: .catalan) == "cat")
        #expect(AliTranslateType.supportLanguagesDictionary[.catalan] == "ca")
        #expect(DeepLService().languageCode(for: .catalan) == "ca")
        #expect(NiuTransService().languageCode(forLanguage: .catalan) == "ca")
    }

    @Test("Brazilian Portuguese Language Code Mapping")
    func testBrazilianPortugueseLanguageCodeMapping() {
        let mapper = AppleLanguageMapper.shared
        #expect(mapper.supportedLanguages[.brazilianPortuguese] == "pt_BR")
        #expect(mapper.supportedLanguages[.portuguese] == "pt_PT")
        #expect(mapper.shortcutLanguageCode(for: .portuguese) == "pt_BR")
        #expect(mapper.shortcutLanguageCode(for: .brazilianPortuguese) == "pt_BR")
        #expect(mapper.shortcutLanguageCode(for: .english) == "en_US")
        #expect(mapper.languageCode(for: .brazilianPortuguese) == "pt-BR")
        #expect(mapper.languageCode(for: .portuguese) == "pt-PT")
        #expect(mapper.language(for: "pt_BR") == .brazilianPortuguese)
        #expect(mapper.language(for: "pt_PT") == .portuguese)
    }

    // MARK: Private

    private let detector = AppleLanguageDetector()
}

// MARK: - LanguageDetectorStub

private final class LanguageDetectorStub: AppleLanguageDetector {
    // MARK: Lifecycle

    init(probabilities: [[NLLanguage: Double]]) {
        self.probabilities = probabilities
        super.init(enableClassicalChineseDetection: false)
    }

    // MARK: Internal

    private(set) var inputs: [String] = []

    override func detectLanguageDict(text: String) -> [NLLanguage: Double] {
        inputs.append(text)
        let index = inputs.count - 1
        return probabilities.indices.contains(index) ? probabilities[index] : [:]
    }

    // MARK: Private

    private let probabilities: [[NLLanguage: Double]]
}
