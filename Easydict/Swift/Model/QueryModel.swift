//
//  QueryModel.swift
//  Easydict
//
//  Created by tisfeng on 2025/12/22.
//

import AppKit
import Combine
import Defaults
import Foundation

/// Model that encapsulates query text, language preferences, and request state.
@objc(EZQueryModel)
@objcMembers
open class QueryModel: NSObject, NSCopying {
    // MARK: Lifecycle

    /// Initializes a new query model and starts observing defaults.
    override convenience init() {
        self.init(observeDefaults: true, observeInitialValue: true)
    }

    init(observeDefaults: Bool, observeInitialValue: Bool = false) {
        super.init()
        if observeDefaults {
            startObservingDefaults(includeInitialValue: observeInitialValue)
        }
    }

    /// Restores an existing input and its normalized query without reprocessing it.
    fileprivate convenience init(inputText: String, queryText: String, observeInitialValue: Bool = false) {
        self.init(observeDefaults: true, observeInitialValue: observeInitialValue)
        inputTextStorage = inputText
        self.queryText = queryText
    }

    // MARK: Public

    // MARK: - NSCopying

    /// Creates a copy of the model for request isolation.
    public func copy(with zone: NSZone? = nil) -> Any {
        let model = QueryModel(inputText: inputText, queryText: queryText, observeInitialValue: true)
        model.actionType = actionType
        model.userSourceLanguage = userSourceLanguage
        model.userTargetLanguage = userTargetLanguage
        model.detectedLanguage = detectedLanguage
        model.ocrImage = ocrImage
        model.queryViewHeight = queryViewHeight
        model.audioURL = audioURL
        model.needDetectLanguage = needDetectLanguage
        model.showAutoLanguage = showAutoLanguage
        model.specifiedTextLanguageDict = specifiedTextLanguageDict.mutableCopy() as? NSMutableDictionary
            ?? NSMutableDictionary()
        model.autoQuery = autoQuery
        model.historyTargetLanguage = historyTargetLanguage
        return model
    }

    // MARK: Internal

    /// Normalized query text derived from the input text.
    private(set) var queryText: String = ""

    /// Selection type for text capture.
    var selectTextType: EZSelectTextType = .accessibility

    /// User selected target language.
    var userTargetLanguage: Language = .auto {
        didSet { historyTargetLanguage = nil }
    }

    /// OCR confidence for the last OCR result.
    var ocrConfidence: CGFloat = 0

    /// Language detection confidence for the last detection result.
    var detectConfidence: CGFloat = 0

    /// Whether to show the auto language indicator.
    var showAutoLanguage: Bool = false

    /// Mapping from query text to a specified language.
    var specifiedTextLanguageDict: NSMutableDictionary = .init()

    func storeSourceLanguageCorrection(_ language: Language) {
        guard !queryText.isEmpty, ocrImage == nil else { return }
        specifiedTextLanguageDict[queryText] = language.rawValue
    }

    /// OCR image for the current query.
    var ocrImage: NSImage?

    /// Audio URL generated for the current query.
    var audioURL: String?

    /// Cached query view height.
    var queryViewHeight: CGFloat = 0

    /// Whether to auto query after updating the model.
    var autoQuery: Bool = true

    /// User selected source language.
    var userSourceLanguage: Language = .auto {
        didSet {
            historyTargetLanguage = nil
            logInfo("User source language changed to: \(userSourceLanguage), self: \(self)")
        }
    }

    // MARK: - Public Properties

    /// User input text.
    var inputText: String {
        get { inputTextStorage }
        set {
            if newValue != inputTextStorage {
                audioURL = nil
                historyTargetLanguage = nil
                needDetectLanguage = true
                queryText = newValue.handlingInputText()
            }

            inputTextStorage = newValue

            if queryText.isEmpty {
                detectedLanguageStorage = .auto
                showAutoLanguage = false
            }
        }
    }

    /// Action type that triggers the query.
    var actionType: ActionType = .none {
        didSet {
            let isOCRAction = actionType == .ocrQuery
                || actionType == .screenshotOCR
                || actionType == .pasteboardOCR
                || actionType == .none
            if !isOCRAction {
                ocrImage = nil
            }
        }
    }

    /// Detected language for the current query text.
    var detectedLanguage: Language {
        get { detectedLanguageStorage }
        set {
            if newValue != detectedLanguageStorage {
                historyTargetLanguage = nil
            }
            detectedLanguageStorage = newValue
            applySpecifiedLanguageOverride()
        }
    }

    /// Effective query source language.
    var queryFromLanguage: Language {
        hasUserSourceLanguage ? userSourceLanguage : detectedLanguage
    }

    /// Effective query target language.
    var queryTargetLanguage: Language {
        let fromLanguage = queryFromLanguage
        if hasUserTargetLanguage {
            return userTargetLanguage
        }
        if let historyTargetLanguage {
            return historyTargetLanguage
        }
        return EZLanguageManager.shared().userTargetLanguage(withSourceLanguage: fromLanguage)
    }

    /// Whether the query source language is not auto.
    var hasQueryFromLanguage: Bool {
        queryFromLanguage != .auto
    }

    /// Whether the user has specified the source language.
    var hasUserSourceLanguage: Bool {
        userSourceLanguage != .auto
    }

    /// Whether the user has specified the target language.
    var hasUserTargetLanguage: Bool {
        userTargetLanguage != .auto
    }

    /// Whether language detection is required for the current query.
    var needDetectLanguage: Bool {
        get { needDetectLanguageStorage }
        set {
            needDetectLanguageStorage = newValue
            if newValue {
                showAutoLanguage = false
            }
            detectedLanguage = detectedLanguageStorage
        }
    }

    // MARK: - Stop Block

    /// Registers a stop block for a service.
    /// - Parameters:
    ///   - stopBlock: Block that cancels the service request.
    ///   - serviceType: Service type identifier.
    @objc(setStopBlock:serviceType:)
    func setStop(_ stopBlock: (() -> ())?, serviceType: String) {
        let previousBlock = stopBlockLock.withLock {
            if let stopBlock {
                return stopBlockDictionary.updateValue(stopBlock, forKey: serviceType)
            }
            return stopBlockDictionary.removeValue(forKey: serviceType)
        }
        // Releasing captured objects may reenter the model, so keep them alive until unlocked.
        withExtendedLifetime(previousBlock) {}
    }

    /// Stops the request for a service type and removes the block.
    /// - Parameter serviceType: Service type identifier.
    func stopServiceRequest(_ serviceType: String) {
        let stopBlock = stopBlockLock.withLock {
            stopBlockDictionary.removeValue(forKey: serviceType)
        }
        // Remove before invoking so reentrant registration survives this stop operation.
        stopBlock?()
    }

    /// Returns whether a service has been stopped.
    /// - Parameter serviceType: Service type identifier.
    /// - Returns: True if no stop block is registered for the service.
    func isServiceStopped(_ serviceType: String) -> Bool {
        stopBlockLock.withLock {
            stopBlockDictionary[serviceType] == nil
        }
    }

    /// Stops the current registrations; callbacks registered after the snapshot remain active.
    func stopAllService() {
        let stopBlocks = stopBlockLock.withLock {
            let blocks = Array(stopBlockDictionary.values)
            stopBlockDictionary.removeAll()
            return blocks
        }
        for stopBlock in stopBlocks {
            stopBlock()
        }
    }

    // MARK: Private

    // MARK: - Stored Properties

    fileprivate var historyTargetLanguage: Language?

    private var inputTextStorage: String = ""
    private var detectedLanguageStorage: Language = .auto
    private var needDetectLanguageStorage: Bool = true
    // Protects only cancellation registrations shared by service tasks and UI callers.
    private let stopBlockLock = NSLock()
    private var stopBlockDictionary: [String: () -> ()] = [:]
    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Defaults Observation

    /// Starts observing language defaults for user preferences.
    private func startObservingDefaults(includeInitialValue: Bool) {
        Defaults.publisher(.queryFromLanguage, options: includeInitialValue ? [.initial] : [])
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] language in
                self?.userSourceLanguage = language
            }
            .store(in: &cancellables)

        Defaults.publisher(.queryToLanguage, options: includeInitialValue ? [.initial] : [])
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] language in
                self?.userTargetLanguage = language
            }
            .store(in: &cancellables)
    }

    // MARK: - Helpers

    fileprivate var specifiedSourceLanguage: Language? {
        specifiedTextLanguageDict[queryText] as? Language
    }

    /// Applies a user specified language override for the current query text.
    private func applySpecifiedLanguageOverride() {
        guard let specifiedSourceLanguage else {
            return
        }
        detectedLanguageStorage = specifiedSourceLanguage
        needDetectLanguageStorage = false
    }
}

// MARK: - QueryHistoryEntry

/// A window's saved translation context and completed service results.
@objc(EZQueryHistoryEntry)
@objcMembers
final class QueryHistoryEntry: NSObject {
    // MARK: Lifecycle

    init(queryModel: QueryModel) {
        inputText = queryModel.inputText
        queryText = queryModel.queryText
        userSourceLanguage = queryModel.userSourceLanguage
        userTargetLanguage = queryModel.userTargetLanguage
        detectedLanguage = queryModel.detectedLanguage
        specifiedSourceLanguage = queryModel.specifiedSourceLanguage
        targetLanguage = queryModel.queryTargetLanguage
        showAutoLanguage = queryModel.showAutoLanguage
    }

    // MARK: Internal

    var firstServiceIdentifier: String?

    @objc(matchesQueryText:)
    func matchesQueryText(_ text: String?) -> Bool {
        queryText == text
    }

    func matches(_ queryModel: QueryModel) -> Bool {
        matchesQueryText(queryModel.queryText) && userSourceLanguage == queryModel.userSourceLanguage
            && userTargetLanguage == queryModel.userTargetLanguage && detectedLanguage == queryModel.detectedLanguage
            && specifiedSourceLanguage == queryModel.specifiedSourceLanguage
            && targetLanguage == queryModel.queryTargetLanguage
    }

    /// Updates the input and normalized spelling of an equivalent query while retaining its saved results.
    func refreshInputIfMatching(_ queryModel: QueryModel) -> Bool {
        guard matches(queryModel) else { return false }
        inputText = queryModel.inputText
        queryText = queryModel.queryText
        return true
    }

    /// Returns an editable model without reapplying the defaults over the restored language selection.
    func makeQueryModel() -> QueryModel {
        let model = QueryModel(inputText: inputText, queryText: queryText)
        model.actionType = .inputQuery
        model.userSourceLanguage = userSourceLanguage
        model.userTargetLanguage = userTargetLanguage
        if let specifiedSourceLanguage {
            model.specifiedTextLanguageDict[queryText] = specifiedSourceLanguage.rawValue
        }
        model.detectedLanguage = detectedLanguage
        model.needDetectLanguage = false
        model.showAutoLanguage = showAutoLanguage
        model.historyTargetLanguage = targetLanguage
        return model
    }

    func storeResult(_ result: QueryResult) {
        guard result.queryText == queryText, result.isStreamFinished, result.hasShowingResult else { return }
        results[result.serviceTypeWithUniqueIdentifier] = result.historyCopy()
    }

    @objc(resultForService:)
    func result(forService identifier: String) -> QueryResult? {
        guard let result = results[identifier]?.historyCopy() else { return nil }
        // Objective-C consumers compare these strings literally, even for equivalent Unicode spellings.
        result.queryText = queryText
        return result
    }

    // MARK: Private

    private var inputText: String
    private var queryText: String
    private let userSourceLanguage: Language
    private let userTargetLanguage: Language
    private let detectedLanguage: Language
    private let specifiedSourceLanguage: Language?
    private let targetLanguage: Language
    private let showAutoLanguage: Bool
    private var results: [String: QueryResult] = [:]
}
