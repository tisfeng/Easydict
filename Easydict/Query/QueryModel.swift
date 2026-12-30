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
open class QueryModel {
    // MARK: Lifecycle

    init(observeLanguageDefaults: Bool = true) {
        if observeLanguageDefaults {
            startObservingDefaults()
        }
    }

    // MARK: Internal

    /// Normalized query text derived from the input text.
    private(set) var queryText: String = ""

    /// User selected target language.
    var userTargetLanguage: TranslationLanguage = .auto

    /// Whether to show the auto language indicator.
    var showAutoLanguage: Bool = false

    /// OCR image for the current query.
    var ocrImage: NSImage?

    /// Audio URL generated for the current query.
    var audioURL: String?

    /// Whether the current query text was formed by appending to existing input.
    var isAppendedQuery: Bool = false

    /// Whether replacement has been invalidated for the current query text.
    var isReplacementInvalidated: Bool = false

    /// User selected source language.
    var userSourceLanguage: TranslationLanguage = .auto {
        didSet {
            logInfo("User source language changed to: \(userSourceLanguage), self: \(self)")
        }
    }

    // MARK: - Public Properties

    /// Reject app URLs before detection or dispatch, including routes exposed by normalization.
    var canQueryText: Bool {
        !queryText.isEmpty && !QueryURL.isAppURL(inputText) && !QueryURL.isAppURL(queryText)
    }

    /// User input text.
    var inputText: String {
        get { inputTextStorage }
        set {
            if newValue != inputTextStorage {
                audioURL = nil
                queryText = newValue.handlingInputText()
                needDetectLanguage = true
            }

            inputTextStorage = newValue

            if queryText.isEmpty {
                detectedLanguageStorage = .auto
                showAutoLanguage = false
                isAppendedQuery = false
                isReplacementInvalidated = false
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
    var detectedLanguage: TranslationLanguage {
        get { detectedLanguageStorage }
        set {
            detectedLanguageStorage = newValue
            applySpecifiedLanguageOverride()
        }
    }

    /// Effective query source language.
    var queryFromLanguage: TranslationLanguage {
        hasUserSourceLanguage ? userSourceLanguage : detectedLanguage
    }

    /// Effective query target language.
    var queryTargetLanguage: TranslationLanguage {
        let fromLanguage = queryFromLanguage
        if hasUserTargetLanguage {
            return userTargetLanguage
        }
        return LanguagePreferences.target(for: fromLanguage)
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

    /// Resets inferred language state without applying a prior text's manual language override.
    func resetDetectedLanguage() {
        detectedLanguageStorage = .auto
        needDetectLanguageStorage = true
        showAutoLanguage = false
    }

    /// Updates input text during streamed OCR previews without applying cached language overrides.
    func updateStreamingOCRPreviewText(_ text: String) {
        if text != inputTextStorage {
            audioURL = nil
            queryText = text.handlingInputText()
            needDetectLanguageStorage = true
            showAutoLanguage = false
        }

        inputTextStorage = text

        if queryText.isEmpty {
            detectedLanguageStorage = .auto
            showAutoLanguage = false
            isAppendedQuery = false
        }
    }

    /// Store corrections under the same normalized text used during detection.
    func rememberSourceLanguage(_ language: TranslationLanguage) {
        needDetectLanguage = false
        guard ocrImage == nil, canQueryText else { return }
        specifiedTextLanguageDict[queryText] = language
    }

    // MARK: - Stop Block

    /// Registers a stop block for a service.
    /// - Parameters:
    ///   - stopBlock: Block that cancels the service request.
    ///   - serviceType: Service type identifier.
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

    private var specifiedTextLanguageDict: [String: TranslationLanguage] = [:]
    private var inputTextStorage: String = ""
    private var detectedLanguageStorage: TranslationLanguage = .auto
    private var needDetectLanguageStorage: Bool = true
    // Protects only cancellation registrations shared by service tasks and UI callers.
    private let stopBlockLock = NSLock()
    private var stopBlockDictionary: [String: () -> ()] = [:]
    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Defaults Observation

    /// Starts observing language defaults for user preferences.
    private func startObservingDefaults() {
        Defaults.publisher(.queryFromLanguage, options: [.initial])
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] language in
                self?.userSourceLanguage = language
            }
            .store(in: &cancellables)

        Defaults.publisher(.queryToLanguage, options: [.initial])
            .map(\.newValue)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] language in
                self?.userTargetLanguage = language
            }
            .store(in: &cancellables)
    }

    // MARK: - Helpers

    /// Applies a user specified language override for the current query text.
    private func applySpecifiedLanguageOverride() {
        guard ocrImage == nil, let specifiedLanguage = specifiedTextLanguageDict[queryText] else {
            return
        }
        detectedLanguageStorage = specifiedLanguage
        needDetectLanguageStorage = false
    }
}
