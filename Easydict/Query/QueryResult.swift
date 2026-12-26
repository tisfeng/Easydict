//
//  QueryResult.swift
//  Easydict
//
//  Created by tisfeng on 2025/12/20.
//  Copyright © 2025 izual. All rights reserved.
//

import CoreGraphics
import Foundation

// MARK: - QueryResult

/// Stores the translation or dictionary results for a query.
public class QueryResult {
    // MARK: Lifecycle

    /// Creates a new query result with default values.
    init() {
        reset()
    }

    // MARK: Internal

    /// Changes only when this object is reused for a new query. Stopping a stream preserves its result.
    private(set) var revision: UInt = 0

    var queryModel: QueryModel = .init()

    var serviceTypeWithUniqueIdentifier: String = ServiceType.youdao.rawValue

    var isLoading: Bool = false
    var isStreamFinished: Bool = true
    var isCombinedOCRInProgress: Bool = false
    var isCombinedOCRFailure: Bool = false
    var combinedOCRRetryRequiresImage: Bool = false

    var queryText: String = ""
    var from: TranslationLanguage = .auto
    var to: TranslationLanguage = .auto

    var dictionaryEntry: DictionaryEntry?
    /// Presentation-only data stays outside the shared HTTP and notebook schema.
    var youdaoSections: YoudaoSections?

    var error: QueryError?

    var fromSpeakURL: String?
    var toSpeakURL: String?

    var raw: Any?

    var promptTitle: String?
    var promptURL: String?

    /// A dictionary response from a text-generating service, without structured dictionary data.
    var isDictionaryDefinition = false

    var htmlString: String?
    var htmlStrings: [String]?
    var innerTexts: [String]?

    /// Optional message set during validation to provide extra context (e.g. streaming auto-disabled).
    var validationMessage: String?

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

    var hasShowingResult: Bool {
        hasTranslatedResult || error != nil || (htmlString?.isEmpty == false)
    }

    var hasTranslatedResult: Bool {
        dictionaryEntry != nil || translatedText != nil || (htmlString?.isEmpty == false)
    }

    var isWarningErrorType: Bool {
        guard let error, !isCombinedOCRFailure else { return false }
        return error.type == .unsupportedLanguage || error.type == .noResult
    }

    /// Prefer selectable dictionary text once it is ready, falling back to the translated text.
    var textForQueryAction: String? {
        if let copiedText, !copiedText.isEmpty { return copiedText }
        return translatedText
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

    var queryFromLanguage: TranslationLanguage {
        queryModel.queryFromLanguage
    }

    var errorMessage: String? {
        error?.localizedDescription
    }

    /// Resets the result to its initial state.
    func reset() {
        revision &+= 1
        queryModel = QueryModel()
        translatedResults = nil
        dictionaryEntry = nil
        youdaoSections = nil
        error = nil
        validationMessage = nil
        serviceTypeWithUniqueIdentifier = ServiceType.youdao.rawValue
        isLoading = false
        queryText = ""
        from = .auto
        to = .auto
        toSpeakURL = nil
        fromSpeakURL = nil
        raw = nil
        promptTitle = nil
        promptURL = nil
        isDictionaryDefinition = false
        isStreamFinished = true
        isCombinedOCRInProgress = false
        isCombinedOCRFailure = false
        combinedOCRRetryRequiresImage = false
        htmlString = nil
        htmlStrings = nil
        innerTexts = nil
        copiedText = nil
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
