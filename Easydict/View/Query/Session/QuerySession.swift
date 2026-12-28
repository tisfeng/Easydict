//
//  QuerySession.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - QuerySession

/// One query per window. Owns the input, language detection and cancellation boundary.
@MainActor
final class QuerySession {
    // MARK: Lifecycle

    init(windowType: QueryWindowType, services: [QueryService], ocrService: QueryService? = nil) {
        self.windowType = windowType
        self.detector = LanguageDetector(model: model)
        self.ocr = OCRController(model: model, service: ocrService)
        self.results = QueryResults(model: model, windowType: windowType)
        // A new window can start OCR before the initial Defaults events reach the main queue.
        model.userSourceLanguage = config.fromLanguage
        model.userTargetLanguage = config.toLanguage
        results.configureRow = { [weak self] row in self?.configure(row) }
        results.install(services)
    }

    deinit {
        pendingDetection?.cancel()
        ocr.cancelOCR()
        model.stopAllService()
    }

    // MARK: Internal

    let windowType: QueryWindowType
    let model = QueryModel()
    let ocr: OCRController
    let results: QueryResults
    let player = PronunciationPlayer()
    var onInput: ((ResultGrowth) -> ())?
    var onReset: ((Bool) -> ())?
    var onLoading: ((Bool) -> ())?
    var onOCRText: ((ResultGrowth, Bool) -> ())?
    var onToggle: (() -> ())?
    var screen: NSScreen?

    var committedInputText: String {
        if isOCRStreamingInProgress {
            if let saved = ocrRestoreSnapshot?.inputText, !saved.isEmpty { return saved }
            return ocrPrefixText ?? ""
        }
        if model.inputText.isEmpty, let saved = ocrRestoreSnapshot?.inputText, !saved.isEmpty {
            return saved
        }
        return model.inputText
    }

    static func combinePreviousText(_ oldText: String, with newText: String) -> String {
        if oldText.isEmpty { return newText }
        if newText.isEmpty { return oldText }
        let trimmedOld = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNew = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedOld.isEmpty { return trimmedNew }
        if trimmedNew.isEmpty { return trimmedOld }
        return "\(trimmedOld)\n\(trimmedNew)"
    }

    func cancelOCRForNonOCRUpdate() {
        cancelPendingOCR()
    }

    func edit(_ text: String) {
        // Same-text user edits (.inputQuery) cancel pending OCR; streamed previews arrive as .ocrQuery.
        if isOCRStreamingInProgress, model.actionType == .inputQuery {
            cancelPendingOCR()
            onLoading?(false)
        }
        guard model.inputText != text else { return }
        let previous = model.inputText.trim()
        if isOCRStreamingInProgress || model.actionType == .inputQuery {
            cancelPendingOCR()
            onLoading?(false)
            if model.actionType != .inputQuery {
                model.ocrImage = nil
                model.actionType = .inputQuery
            }
        }
        model.inputText = text
        onInput?(.none)
        if previous != text.trim() {
            cancelDetection()
            guard model.canQueryText else { return }
            pendingDetection = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.detect()
            }
        }
    }

    func clearInput() {
        cancelDetection()
        ocrPrefixText = nil
        cancelPendingOCR()
        onLoading?(false)
        player.stop()
        model.ocrImage = nil
        model.inputText = ""
        onInput?(.none)
    }

    func clear() {
        onReset?(true)
        results.reset()
        clearInput()
    }

    func start(
        _ text: String,
        action: ActionType,
        continuingOCR: Bool = false,
        forcedServiceIDs: [String] = []
    ) {
        guard !text.trim().isEmpty, !QueryURL.isAppURL(text) else { return }
        let cancelledInFlightOCR = !continuingOCR && isOCRStreamingInProgress
        let resolvedAction: ActionType = (cancelledInFlightOCR && (action == .ocrQuery || action == .pasteboardOCR))
            ? .inputQuery : action
        cancelDetection()
        cancelPendingOCR()
        onLoading?(false)
        if !continuingOCR { onReset?(text != model.inputText) }
        let hadOCRImage = model.ocrImage != nil
        let previousInput = model.inputText
        let isNewInvokeQuery = resolvedAction == .invokeQuery
            && (model.actionType != .invokeQuery || text != previousInput)
        model.actionType = resolvedAction
        if resolvedAction != .ocrQuery, resolvedAction != .pasteboardOCR { model.ocrImage = nil }
        model.inputText = text
        if hadOCRImage, model.ocrImage == nil, text == previousInput {
            model.detectedLanguage = model.detectedLanguage
        }
        if resolvedAction == .invokeQuery { model.isAppendedQuery = false }
        if isNewInvokeQuery { model.isReplacementInvalidated = false }
        onInput?(.none)
        results.reset()
        for id in forcedServiceIDs {
            results.update(id, autoQuery: true, startQuery: false)
        }
        afterDetection { [weak self] in self?.run() }
    }

    func detect(_ completion: (() -> ())? = nil) {
        pendingDetection?.cancel()
        pendingDetection = nil
        guard !isOCROwningModel, model.canQueryText else { return }
        let text = model.queryText
        detector.detectText(text) { [weak self, revision] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.revision == revision, !isOCROwningModel, model.queryText == text else { return }
                model.showAutoLanguage = !text.isEmpty
                onInput?(.none)
                completion?()
            }
        }
    }

    func retry(language: TranslationLanguage) {
        player.stop()
        cancelDetection()
        if model.ocrImage != nil {
            if config.enableAppendMode || hasAppendOCRPrefix, !isOCRStreamingInProgress, ocrRestoreSnapshot == nil {
                ocrRestoreSnapshot = makeOCRRestoreSnapshot()
            }
            let preservedText = hasAppendOCRPrefix ? committedInputText : ""
            isOCRStreamingInProgress = false
            ocrRequestToken &+= 1
            ocr.cancelOCR()
            model.inputText = preservedText
        } else {
            ocr.cancelOCR()
        }
        if language == .auto, model.ocrImage != nil {
            model.resetDetectedLanguage()
        } else {
            model.detectedLanguage = language
            model.needDetectLanguage = language == .auto
        }
        if let image = model.ocrImage, model.actionType == .ocrQuery || model.actionType == .pasteboardOCR {
            recognize(image, action: model.actionType, autoQuery: true)
        } else if model.inputText.trim().isEmpty {
            results.reset()
            onInput?(.none)
        } else {
            start(model.inputText, action: model.actionType)
        }
    }

    func recognize(_ image: NSImage, action: ActionType, autoQuery: Bool) {
        let isNewImage = image !== model.ocrImage
        let wasOCRInProgress = isOCRStreamingInProgress
        let hasCommittedPrefix = !committedInputText.trim().isEmpty
        if config.enableAppendMode, isNewImage, !wasOCRInProgress, ocrRestoreSnapshot == nil, hasCommittedPrefix {
            ocrRestoreSnapshot = makeOCRRestoreSnapshot()
        }
        let restoreSnapshot = ocrRestoreSnapshot ?? makeOCRRestoreSnapshot()
        ocrRequestToken &+= 1
        let requestToken = ocrRequestToken
        cancelDetection()
        if isNewImage {
            if config.enableAppendMode, hasCommittedPrefix {
                ocrPrefixText = committedInputText
                if wasOCRInProgress {
                    isOCRStreamingInProgress = false
                    ocr.cancelOCR()
                    model.inputText = ocrPrefixText ?? ""
                }
            } else {
                ocrPrefixText = nil
                ocrRestoreSnapshot = nil
            }
            model.resetDetectedLanguage()
        }

        ocr.cancelOCR()
        onReset?(true)
        model.actionType = action
        let hasAppendPrefix = hasAppendOCRPrefix
        let combined = (autoQuery && !hasAppendPrefix) ? ocr.combinedOCRService(in: results.services) : nil
        let source = model.queryFromLanguage
        let detect = model.needDetectLanguage
        let explicitLanguage: TranslationLanguage? = (!detect && !model.hasUserSourceLanguage && source != .auto)
            ? source : nil
        let appendContext = hasAppendPrefix
            ? AppendOCRContext(snapshot: restoreSnapshot, explicitLanguage: explicitLanguage)
            : nil
        if !hasAppendPrefix {
            results.reset()
            model.inputText = ""
            if !detect { model.detectedLanguage = source }
            model.needDetectLanguage = detect
        } else {
            disableRowReplacements()
        }
        model.ocrImage = image
        onInput?(.none)
        onLoading?(true)
        isOCRStreamingInProgress = true
        var streamed = false
        let mode: ResultGrowth = combined?.deliversIncrementalOCRTranslation == false ? .batch : .incremental
        let progress: (String) -> () = { [weak self] text in
            guard let self, ocrRequestToken == requestToken else { return }
            streamed = true
            onLoading?(false)
            if hasAppendPrefix, let prefix = ocrPrefixText, !prefix.isEmpty {
                model.updateStreamingOCRPreviewText(Self.combinePreviousText(prefix, with: text))
            }
            onOCRText?(mode, false)
        }
        let completion: (QueryModel, Error?) -> () = { [weak self, weak combined] _, error in
            guard let self, ocrRequestToken == requestToken else { return }
            let growth = combined == nil && !streamed ? ResultGrowth.batch : mode
            finishRecognition(
                error,
                growth: growth,
                autoQuery: autoQuery,
                combined: combined,
                appendContext: appendContext
            )
        }
        guard let combined, let row = results.rows.first(where: { $0.service === combined }) else {
            ocr.ocrAndDetectText(progress: progress, completion: completion)
            return
        }
        let record = config.enableQueryRecords
        ocr.ocrAndTranslate(
            using: combined, progress: progress, ocrCompletion: completion
        ) { [weak self, weak row] _ in
            if let row { self?.results.combinedStateChanged(row) }
        } translation: { [weak self, weak row] result, error in
            guard let self, let row, row.result === result else { return }
            results.receive(row, error: error, text: result.queryText, record: record, growth: mode)
        }
    }

    func reverse() {
        let first = results.first
        guard let reverse = ReverseTranslation(
            model: model, result: first?.result, streaming: first?.service.isStream() == true
        ) else { return }
        if let input = reverse.input {
            if reverse.keepsAutomaticSelection {
                start(input, action: .inputQuery)
                return
            }
            model.inputText = input
            model.actionType = .inputQuery
        }
        model.userSourceLanguage = reverse.source
        model.userTargetLanguage = reverse.target
        config.fromLanguage = reverse.source
        config.toLanguage = reverse.target
        retry(language: .auto)
    }

    func toggleAudio() {
        if player.isPlaying {
            player.stop()
        } else if isOCROwningModel {
            return
        } else if model.hasQueryFromLanguage {
            playAudio()
        } else {
            detect { [weak self] in self?.playAudio() }
        }
    }

    func reload(_ services: [QueryService], autoQuery: Bool) {
        cancelDetection()
        let pendingAppendSnapshot = isOCRStreamingInProgress ? ocrRestoreSnapshot : nil
        cancelPendingOCR()
        onLoading?(false)
        if let pendingAppendSnapshot {
            restoreOCRAppendState(from: pendingAppendSnapshot, resumeInterruptedCombined: false)
        }
        results.install(services)
        if autoQuery, model.canQueryText {
            onReset?(false)
            afterDetection { [weak self] in self?.run() }
        }
    }

    // MARK: Private

    private struct OCRRestoreSnapshot {
        let inputText: String
        let ocrImage: NSImage?
        let prefixText: String?
        let detectedLanguage: TranslationLanguage
        let needDetectLanguage: Bool
        let showAutoLanguage: Bool
        let actionType: ActionType
        let isAppendedQuery: Bool
        let interruptedCombinedServiceIDs: [String]
    }

    private struct AppendOCRContext {
        let snapshot: OCRRestoreSnapshot
        let explicitLanguage: TranslationLanguage?
    }

    private let detector: LanguageDetector
    private let config = AppConfiguration.shared
    private var pendingDetection: Task<(), Never>?
    private var revision: UInt = 0
    private var ocrPrefixText: String?
    private var ocrRestoreSnapshot: OCRRestoreSnapshot?
    private var isOCRStreamingInProgress = false
    private var ocrRequestToken: UInt64 = 0
    private var deferredExpansionRows: [ObjectIdentifier] = []
    private var deferredServiceUpdates: [String] = []

    private var hasAppendOCRPrefix: Bool {
        !(ocrPrefixText?.trim().isEmpty ?? true)
    }

    private var isOCROwningModel: Bool {
        isOCRStreamingInProgress || ocr.isPerformingStandaloneOCR || ocr.isAwaitingCombinedOCRSource
    }

    private func cancelPendingOCR() {
        isOCRStreamingInProgress = false
        ocrRestoreSnapshot = nil
        deferredExpansionRows.removeAll()
        deferredServiceUpdates.removeAll()
        ocrRequestToken &+= 1
        ocr.cancelOCR()
    }

    private func makeOCRRestoreSnapshot() -> OCRRestoreSnapshot {
        OCRRestoreSnapshot(
            inputText: committedInputText,
            ocrImage: model.ocrImage,
            prefixText: ocrPrefixText,
            detectedLanguage: model.detectedLanguage,
            needDetectLanguage: model.needDetectLanguage,
            showAutoLanguage: model.showAutoLanguage,
            actionType: model.actionType,
            isAppendedQuery: model.isAppendedQuery,
            interruptedCombinedServiceIDs: results.rows
                .filter { $0.result.isCombinedOCRInProgress }
                .map { $0.service.serviceTypeWithUniqueIdentifier() }
        )
    }

    private func restoreOCRAppendState(
        from snapshot: OCRRestoreSnapshot,
        resumeInterruptedCombined: Bool = true
    ) {
        let restoredText = snapshot.inputText.isEmpty ? (ocrPrefixText ?? "") : snapshot.inputText
        model.inputText = restoredText
        ocrPrefixText = snapshot.prefixText
        model.actionType = snapshot.actionType
        model.ocrImage = snapshot.ocrImage
        model.isAppendedQuery = snapshot.isAppendedQuery
        if !restoredText.trim().isEmpty {
            model.isReplacementInvalidated = true
        }
        model.detectedLanguage = snapshot.detectedLanguage
        // Restore showAutoLanguage last because setting needDetectLanguage resets it when true.
        model.needDetectLanguage = snapshot.needDetectLanguage
        model.showAutoLanguage = snapshot.showAutoLanguage
        onInput?(.none)
        if resumeInterruptedCombined, !snapshot.interruptedCombinedServiceIDs.isEmpty {
            let interruptedIDs = Set(snapshot.interruptedCombinedServiceIDs)
            let rowsToResume = results.rows.filter {
                interruptedIDs.contains($0.service.serviceTypeWithUniqueIdentifier())
                    && $0.service.enabledQuery && $0.isExpanded
            }
            if !rowsToResume.isEmpty {
                afterDetection { [weak self] in
                    guard let self, !isOCROwningModel else { return }
                    for row in rowsToResume
                        where results.contains(row) && row.service.enabledQuery && row.isExpanded {
                        results.retry(row)
                    }
                }
            }
        }
    }

    private func cancelDetection() {
        revision &+= 1
        detector.invalidatePendingDetection()
        pendingDetection?.cancel()
        pendingDetection = nil
    }

    private func afterDetection(_ action: @escaping () -> ()) {
        if model.needDetectLanguage { detect(action) } else { action() }
    }

    private func run(reusing combined: QueryService? = nil) {
        guard model.canQueryText else { return }
        results.run(reusing: combined)
        if config.autoPlayAudio, model.queryText.isEnglishWord(withLanguage: model.queryFromLanguage) {
            playAudio()
        }
    }

    private func finishRecognition(
        _ error: Error?,
        growth: ResultGrowth,
        autoQuery: Bool,
        combined: StreamService?,
        appendContext: AppendOCRContext?
    ) {
        isOCRStreamingInProgress = false
        ocrRestoreSnapshot = nil
        let deferredExpansions = deferredExpansionRows
        deferredExpansionRows.removeAll()
        let deferredUpdates = deferredServiceUpdates
        deferredServiceUpdates.removeAll()
        onLoading?(false)
        if (error as? CocoaError)?.code == .userCancelled {
            if let appendContext {
                restoreOCRAppendState(from: appendContext.snapshot)
            }
            return
        }
        AnalyticsService.logEvent(withName: "ocr", parameters: [
            "detectedLanguage": model.detectedLanguage.rawValue, "actionType": model.actionType.rawValue,
        ])
        if let error {
            if let appendContext {
                restoreOCRAppendState(from: appendContext.snapshot)
            }
            AppToast.showOCRError(error, on: screen)
            return
        }
        let ocrText = model.inputText
        if let appendContext, ocrText.trim().isEmpty {
            restoreOCRAppendState(from: appendContext.snapshot)
            return
        }
        if let appendContext, let prefix = ocrPrefixText, !prefix.isEmpty {
            model.inputText = Self.combinePreviousText(prefix, with: ocrText)
            if let explicitLanguage = appendContext.explicitLanguage {
                model.detectedLanguage = explicitLanguage
                model.needDetectLanguage = false
            }
        }
        model.showAutoLanguage = true
        onOCRText?(growth, true)
        if config.autoCopyOCRText { ocrText.copyToPasteboard() }
        if model.inputText.isURL() {
            model.inputText += " "
            onInput?(.none)
            return
        }
        guard autoQuery else {
            if appendContext != nil { results.reset() }
            let rowsToExpand = results.rows.filter { deferredExpansions.contains(ObjectIdentifier($0)) }
            if !rowsToExpand.isEmpty || !deferredUpdates.isEmpty {
                replayDeferredPostOCRQueries(expansions: rowsToExpand, serviceUpdates: deferredUpdates)
            } else if appendContext != nil, model.needDetectLanguage {
                detect()
            }
            return
        }
        if let combined, combined.canReuseOCRTranslation(for: model) {
            for id in deferredUpdates where id != combined.serviceTypeWithUniqueIdentifier() {
                results.update(id, autoQuery: true, startQuery: false)
            }
            run(reusing: combined)
        } else {
            start(
                model.inputText,
                action: model.actionType,
                continuingOCR: true,
                forcedServiceIDs: deferredUpdates
            )
        }
    }
}

extension QuerySession {
    func updateService(_ identifier: String, autoQuery: Bool) {
        if isOCROwningModel, autoQuery {
            if !deferredServiceUpdates.contains(identifier) {
                deferredServiceUpdates.append(identifier)
            }
            results.update(identifier, autoQuery: false)
            return
        }
        results.update(identifier, autoQuery: autoQuery)
    }

    private func configure(_ row: ResultRowState) {
        row.onQuery = { [weak self] text in
            guard let self else { return }
            start(text, action: model.actionType)
        }
        row.onReplace = { [weak self] in
            self?.disableRowReplacements()
        }
        row.onRetry = { [weak self, weak row] in
            guard let self, let row, !isOCROwningModel, results.contains(row) else { return }
            if row.result.combinedOCRRetryRequiresImage, let image = model.ocrImage,
               row.result.queryText == model.queryText {
                row.service.enabledQuery = true
                recognize(image, action: model.actionType, autoQuery: true)
            } else {
                results.retry(row)
            }
        }
        row.onToggle = { [weak self, weak row] in
            if let row { self?.toggle(row) }
        }
    }

    private func disableRowReplacements() {
        model.isReplacementInvalidated = true
        for row in results.rows where row.showReplacement {
            row.disableReplacement()
            results.onRefresh?(row, .none)
        }
    }

    private func replayDeferredPostOCRQueries(
        expansions rows: [ResultRowState],
        serviceUpdates: [String]
    ) {
        var started: [(ResultRowState, UInt)] = []
        for row in rows where results.contains(row) {
            row.expandManually()
            row.service.enabledQuery = true
            if !row.result.isCombinedOCRInProgress, results.prepareExpansion(row) {
                started.append((row, row.result.revision))
            }
            results.onRefresh?(row, .none)
        }
        if !rows.isEmpty { onToggle?() }
        let updates = serviceUpdates.filter { id in
            results.rows.contains { $0.service.serviceTypeWithUniqueIdentifier() == id }
        }
        guard !started.isEmpty || !updates.isEmpty else {
            if model.needDetectLanguage { detect() }
            return
        }
        afterDetection { [weak self] in
            guard let self, !isOCROwningModel else { return }
            for id in updates {
                results.update(id, autoQuery: true)
            }
            for (row, generation) in started {
                guard row.isExpanded, results.contains(row), row.result.revision == generation,
                      !row.result.isCombinedOCRInProgress,
                      !row.result.hasShowingResult, !row.result.isLoading else { continue }
                results.start(row)
            }
        }
    }

    private func toggle(_ row: ResultRowState) {
        guard results.contains(row) else { return }
        row.service.enabledQuery = row.isExpanded
        let rowID = ObjectIdentifier(row)
        if isOCROwningModel {
            if row.isExpanded {
                if !deferredExpansionRows.contains(rowID) { deferredExpansionRows.append(rowID) }
            } else {
                deferredExpansionRows.removeAll { $0 == rowID }
            }
        }
        let needsQuery = row.isExpanded && !isOCROwningModel
            && !row.result.isCombinedOCRInProgress && results.prepareExpansion(row)
        results.onRefresh?(row, .none)
        onToggle?()
        guard needsQuery else { return }
        let generation = row.result.revision
        afterDetection { [weak self, weak row] in
            guard let self, let row, row.isExpanded, results.contains(row), row.result.revision == generation,
                  !isOCROwningModel, !row.result.isCombinedOCRInProgress,
                  !row.result.hasShowingResult, !row.result.isLoading else { return }
            results.start(row)
        }
    }

    private func playAudio() {
        guard model.canQueryText else { return }
        let language = model.queryFromLanguage
        let useYoudao = config.preferYoudaoTTSForEnglishWord && model.queryText.isEnglishWord(withLanguage: language)
        let type = useYoudao ? ServiceType.youdao : config.defaultTTSServiceType
        let service = results.services.last { $0.serviceType() == type }
            ?? ServiceStore.shared.service(type.rawValue, windowType: windowType)
            ?? QueryServiceFactory.shared.service(withTypeId: type.rawValue)
        player.play(
            model.queryText,
            language: language,
            accent: config.pronunciation == .uk ? "uk" : "us",
            service: service
        )
    }
}
