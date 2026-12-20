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
}

// MARK: - QueryResult

/// Stores the translation or dictionary results for a query.
@objcMembers
@objc(EZQueryResult)
public class QueryResult: NSObject {
    // MARK: Lifecycle

    /// Creates a new query result with default values.
    override init() {
        queryModel = QueryModel()
        super.init()
        reset()
    }

    /// The default stored values are sufficient for detached history data.
    private init(historyModel: QueryModel) {
        queryModel = historyModel
        super.init()
    }

    // MARK: Internal

    var queryModel: QueryModel

    var serviceTypeWithUniqueIdentifier: String = ServiceType.youdao.rawValue

    /// The stream service's selected model when its request began. An empty ID denotes the CLI default.
    var requestedModelIdentifier: String?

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

    /// Reports an explicit stop once the visible result is finished.
    var didStopBlock: ((QueryResult) -> ())?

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

    /// Stops the request and publishes the finished result to its owner.
    func stopQuery() {
        queryModel.stopServiceRequest(serviceTypeWithUniqueIdentifier)
        isStreamFinished = true
        let callback = didStopBlock
        didStopBlock = nil
        callback?(self)
    }

    @objc(canRestoreForService:)
    func canRestore(for service: QueryService) -> Bool {
        guard let streamService = service as? StreamService, hasTranslatedResult else { return true }
        return requestedModelIdentifier == streamService.model
    }

    /// Copies presentation data without retaining the live request model or WebView state.
    @nonobjc func historyCopy() -> QueryResult {
        let copy = QueryResult(historyModel: QueryModel(observeDefaults: false))
        copy.serviceTypeWithUniqueIdentifier = serviceTypeWithUniqueIdentifier
        copy.requestedModelIdentifier = requestedModelIdentifier
        copy.queryText = queryText
        copy.from = from
        copy.to = to
        copy.isShowing = isShowing
        copy.manualShow = manualShow
        copy.translatedResults = translatedResults
        copy.wordResult = wordResult
        copy.error = error
        copy.isCombinedOCRFailure = isCombinedOCRFailure
        copy.validationMessage = validationMessage
        copy.fromSpeakURL = fromSpeakURL
        copy.toSpeakURL = toSpeakURL
        copy.promptTitle = promptTitle
        copy.promptURL = promptURL
        copy.showBigWord = showBigWord
        copy.translateResultsTopInset = translateResultsTopInset
        copy.htmlString = htmlString
        copy.htmlStrings = htmlStrings
        copy.innerTexts = innerTexts
        copy.copiedText = storedCopiedText
        copy.markdownRenderingOverride = markdownRenderingOverride
        return copy
    }

    /// Resets the result to its initial state.
    func reset() {
        queryModel = QueryModel()
        translatedResults = nil
        wordResult = nil
        error = nil
        validationMessage = nil
        serviceTypeWithUniqueIdentifier = ServiceType.youdao.rawValue
        requestedModelIdentifier = nil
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
        didStopBlock = nil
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
