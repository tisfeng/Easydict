//
//  QueryResult.swift
//  Easydict
//
//  Created by tisfeng on 2025/12/20.
//  Copyright © 2025 izual. All rights reserved.
//

import CoreGraphics
import Defaults
import Foundation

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

// MARK: - EZWordPhonetic

/// Represents a phonetic item for a dictionary word.
@objcMembers
class EZWordPhonetic: NSObject {
    var word: String = ""
    var language: Language = .auto
    var value: String?
    var speakURL: String?
    var name: String?
    var accent: String?
}

// MARK: - EZTranslatePart

/// Represents a grouped translation item by part of speech.
@objcMembers
class EZTranslatePart: NSObject {
    // MARK: Internal

    var means: [String] = []

    var part: String? {
        get { storedPart }
        set { storedPart = newValue.map(partAbbreviation) ?? newValue }
    }

    // MARK: Private

    private var storedPart: String?
}

// MARK: - EZTranslateExchange

/// Represents a word form exchange entry.
@objcMembers
class EZTranslateExchange: NSObject {
    var name: String = ""
    var words: [String] = []
}

// MARK: - EZTranslateSimpleWord

/// Represents a simple dictionary entry for a word or phrase.
@objcMembers
class EZTranslateSimpleWord: NSObject {
    // MARK: Internal

    var word: String = ""

    var part: String? {
        get { storedPart }
        set { storedPart = newValue.map(partAbbreviation) ?? newValue }
    }

    var means: [String]? {
        didSet { cachedMeansText = nil }
    }

    var meansText: String {
        if let cachedMeansText {
            return cachedMeansText
        }

        let joinedText = means?.joined(separator: "; ") ?? ""
        cachedMeansText = joinedText
        return joinedText
    }

    var showPartMeans: Bool = false {
        didSet {
            guard showPartMeans else { return }
            let pos = part?.isEmpty == false ? "\(part ?? "")  " : ""
            cachedMeansText = "\(pos)\(meansText)"
        }
    }

    // MARK: Private

    private var storedPart: String?
    private var cachedMeansText: String?
}

// MARK: - EZTranslateWordResult

/// Contains detailed word translation data returned by dictionary services.
@objcMembers
class EZTranslateWordResult: NSObject {
    var phonetics: [EZWordPhonetic]?
    var parts: [EZTranslatePart]?
    var exchanges: [EZTranslateExchange]?
    var simpleWords: [EZTranslateSimpleWord]?
    var tags: [String]?
    var etymology: String?
    var synonyms: [EZTranslatePart]?
    var antonyms: [EZTranslatePart]?
    var collocation: [EZTranslatePart]?
    /// Collins frequency band, 1–5 stars; 0 when unknown.
    var collinsStar: Int = 0
    /// Senses from the Collins English-Chinese dictionary, in dictionary order.
    var collinsSenses: [EZCollinsSense]?
    /// Bilingual example sentences for the queried word.
    var exampleSentences: [EZExampleSentence]?

    /// Collins senses to render now, or `nil` while the Youdao Collins section is turned off.
    ///
    /// The parser always keeps `collinsSenses`, so an open card can hide and restore the section
    /// when the setting changes, without another lookup.
    var visibleCollinsSenses: [EZCollinsSense]? {
        Defaults[.youdaoShowCollins] ? collinsSenses : nil
    }

    /// Example sentences to render now, or `nil` while the Youdao example section is turned off.
    var visibleExampleSentences: [EZExampleSentence]? {
        Defaults[.youdaoShowExampleSentences] ? exampleSentences : nil
    }
}

// MARK: - EZExampleSentence

/// An example sentence with its translation.
///
/// `text` may contain `<b>` tags around the queried word, as Youdao and Collins mark it.
@objcMembers
class EZExampleSentence: NSObject {
    // MARK: Lifecycle

    init(text: String, translation: String?) {
        self.text = text
        self.translation = translation
    }

    // MARK: Internal

    let text: String
    let translation: String?
}

// MARK: - EZCollinsSense

/// One numbered sense of a Collins English-Chinese entry.
@objcMembers
class EZCollinsSense: NSObject {
    /// Collins grammar code, such as `V-I` or `N-COUNT`.
    var partOfSpeech: String?
    /// Register label such as `正式` (formal).
    var register: String?
    /// Short Chinese gloss, such as `下降`.
    var meaning: String?
    /// The English definition, which may contain `<b>` tags.
    var definition: String = ""
    var examples: [EZExampleSentence] = []
}

// MARK: - QueryResult

/// Stores the translation or dictionary results for a query.
@objcMembers
@objc(EZQueryResult)
public class QueryResult: NSObject {
    // MARK: Lifecycle

    /// Creates a new query result with default values.
    override init() {
        super.init()
        reset()
    }

    // MARK: Internal

    var queryModel: QueryModel = .init()

    var serviceTypeWithUniqueIdentifier: String = ServiceType.youdao.rawValue

    var isShowing: Bool = false
    var viewHeight: CGFloat = 0

    var isLoading: Bool = false
    var isStreamFinished: Bool = true
    var isCombinedOCRInProgress: Bool = false
    var isCombinedOCRFailure: Bool = false
    var combinedOCRRetryRequiresImage: Bool = false

    var queryText: String = ""
    var from: Language = .auto
    var to: Language = .auto

    var wordResult: EZTranslateWordResult?

    var error: QueryError?

    var manualShow: Bool = false

    var fromSpeakURL: String?
    var toSpeakURL: String?

    @nonobjc var raw: Any?

    var promptTitle: String?
    var promptURL: String?

    var showBigWord: Bool = false
    var translateResultsTopInset: CGFloat = 0

    var htmlString: String?
    var htmlStrings: [String]?
    var innerTexts: [String]?

    var didFinishLoadingHTMLBlock: (@convention(block) () -> ())?

    var webViewManager: EZWebViewManager = .init()

    var showReplaceButton: Bool = false

    /// Optional message set during validation to provide extra context (e.g. streaming auto-disabled).
    var validationMessage: String?

    /// Per-result override for Markdown rendering. `nil` defers to the global
    /// `Defaults[.enableMarkdownRendering]` value; a non-nil value reflects an
    /// explicit toggle on the inline button next to this card. Reset on each
    /// new query so a fresh result tracks the global setting again.
    var markdownRenderingOverride: Bool?

    var translatedResults: [String]? {
        get {
            translatedResultsLock.lock()
            defer { translatedResultsLock.unlock() }
            return translatedResultsStorage
        }
        set {
            translatedResultsLock.lock()
            translatedResultsStorage = newValue
            translatedResultsLock.unlock()
        }
    }

    var translatedText: String? {
        guard let translatedResults else { return nil }
        return translatedResults.joined(separator: "\n")
    }

    /// Effective Markdown rendering decision for this result. The per-result
    /// override (set via the inline toggle button) wins; otherwise the global
    /// `Defaults[.enableMarkdownRendering]` value is used.
    var isMarkdownRenderingEnabled: Bool {
        markdownRenderingOverride ?? Defaults[.enableMarkdownRendering]
    }

    var hasShowingResult: Bool {
        hasTranslatedResult || error != nil || (htmlString?.isEmpty == false)
    }

    var hasTranslatedResult: Bool {
        wordResult != nil || translatedText != nil || (htmlString?.isEmpty == false)
    }

    var isWarningErrorType: Bool {
        guard let error, !isCombinedOCRFailure else { return false }
        return error.type == .unsupportedLanguage || error.type == .noResult
    }

    var copiedText: String? {
        get {
            guard htmlString?.isEmpty == false else {
                return translatedText
            }
            return storedCopiedText
        }
        set {
            storedCopiedText = newValue
        }
    }

    var queryFromLanguage: Language {
        queryModel.queryFromLanguage
    }

    var errorMessage: String? {
        error?.localizedDescription
    }

    /// Returns property names that should be ignored by MJExtension.
    class func mj_ignoredPropertyNames() -> [String] {
        []
    }

    /// Flips the Markdown rendering decision for this result, overriding the
    /// global setting until the result is reset by a new query.
    func toggleMarkdownRendering() {
        markdownRenderingOverride = !isMarkdownRenderingEnabled
    }

    /// Resets the result to its initial state.
    func reset() {
        queryModel = QueryModel()
        translatedResults = nil
        wordResult = nil
        error = nil
        validationMessage = nil
        serviceTypeWithUniqueIdentifier = ServiceType.youdao.rawValue
        isShowing = false
        isLoading = false
        viewHeight = 0
        queryText = ""
        from = .auto
        to = .auto
        toSpeakURL = nil
        fromSpeakURL = nil
        raw = nil
        promptTitle = nil
        promptURL = nil
        showBigWord = false
        translateResultsTopInset = 0
        isStreamFinished = true
        isCombinedOCRInProgress = false
        isCombinedOCRFailure = false
        combinedOCRRetryRequiresImage = false
        manualShow = false
        htmlString = nil
        htmlStrings = nil
        innerTexts = nil
        copiedText = nil
        didFinishLoadingHTMLBlock = nil
        webViewManager.reset()
        showReplaceButton = false
        markdownRenderingOverride = nil
    }

    /// Converts translated results to Traditional Chinese.
    func convertToTraditionalChineseResult() {
        translatedResults = translatedResults?.toTraditionalChineseTexts()
    }

    // MARK: Private

    private let translatedResultsLock = NSLock()
    private var translatedResultsStorage: [String]?
    private var storedCopiedText: String?
}
