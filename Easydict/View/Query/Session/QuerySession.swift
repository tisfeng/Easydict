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

    init(windowType: QueryWindowType, services: [QueryService]) {
        self.windowType = windowType
        self.detector = LanguageDetector(model: model)
        self.ocr = OCRController(model: model)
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
        ocrPrefixText = nil
        cancelPendingOCR()
    }

    func edit(_ text: String) {
        let isEmptyEdit = text.trim().isEmpty
        if isEmptyEdit {
            deferredExpansionServiceIDs.removeAll()
            deferredServiceUpdates.removeAll()
        }
        // Same-text user edits (.inputQuery) cancel pending OCR; streamed previews arrive as .ocrQuery.
        if isOCRStreamingInProgress, model.actionType == .inputQuery {
            cancelPendingOCR(clearDeferredActions: isEmptyEdit)
            onLoading?(false)
        }
        guard model.inputText != text else { return }
        let previous = model.inputText.trim()
        if isOCRStreamingInProgress || model.actionType == .inputQuery || model.ocrImage != nil {
            cancelPendingOCR(clearDeferredActions: isEmptyEdit)
            onLoading?(false)
            ocrPrefixText = nil
            if model.actionType == .ocrQuery || model.actionType == .pasteboardOCR {
                model.ocrImage = nil
                model.actionType = .inputQuery
            } else if model.ocrImage != nil {
                model.ocrImage = nil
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
        forcedServiceIDs: [String] = [],
        deferredExpansionIDs: [String] = []
    ) {
        guard !text.trim().isEmpty, !QueryURL.isAppURLInput(text) else { return }
        let cancelledInFlightOCR = !continuingOCR && isOCRStreamingInProgress
        let resolvedAction: ActionType = (cancelledInFlightOCR && (action == .ocrQuery || action == .pasteboardOCR))
            ? .inputQuery : action
        let carriesCancelledOCRWork = !continuingOCR && resolvedAction == .inputQuery
        let cancelledUpdates = carriesCancelledOCRWork ? deferredServiceUpdates : []
        let cancelledExpansions = carriesCancelledOCRWork ? deferredExpansionServiceIDs : []
        cancelDetection()
        cancelPendingOCR()
        onLoading?(false)
        if !continuingOCR { onReset?(text != model.inputText) }
        let hadOCRImage = model.ocrImage != nil
        let previousInput = model.inputText
        let isNewInvokeQuery = resolvedAction == .invokeQuery
            && (model.actionType != .invokeQuery || text != previousInput)
        model.actionType = resolvedAction
        if resolvedAction != .ocrQuery, resolvedAction != .pasteboardOCR {
            model.ocrImage = nil
            ocrPrefixText = nil
        }
        model.inputText = text
        if hadOCRImage, model.ocrImage == nil, text == previousInput {
            model.detectedLanguage = model.detectedLanguage
        }
        if resolvedAction == .invokeQuery { model.isAppendedQuery = false }
        if isNewInvokeQuery { model.isReplacementInvalidated = false }
        onInput?(.none)
        results.reset()
        let serviceUpdates = forcedServiceIDs + cancelledUpdates.filter { !forcedServiceIDs.contains($0) }
        let expansionIDs = deferredExpansionIDs + cancelledExpansions.filter { !deferredExpansionIDs.contains($0) }
        refreshStaleEnabledServices(excluding: serviceUpdates)
        let explicitRows = (serviceUpdates.isEmpty && expansionIDs.isEmpty)
            ? []
            : prepareExplicitRows(serviceUpdates: serviceUpdates, expansionIDs: expansionIDs)
        afterDetection { [weak self] in
            guard let self else { return }
            run()
            startExplicitRows(explicitRows)
        }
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
        let wasOCRInProgress = isOCRStreamingInProgress
        let willRecognize = model.ocrImage != nil
            && (model.actionType == .ocrQuery || model.actionType == .pasteboardOCR)
        if model.ocrImage != nil {
            if config.enableAppendMode || hasAppendOCRPrefix, !wasOCRInProgress, ocrRestoreSnapshot == nil {
                ocrRestoreSnapshot = makeOCRRestoreSnapshot()
            }
            let preservedText = hasAppendOCRPrefix ? committedInputText : ""
            if willRecognize {
                isOCRStreamingInProgress = false
                ocrRequestToken &+= 1
                ocr.cancelOCR()
            } else {
                cancelPendingOCR(clearDeferredActions: preservedText.trim().isEmpty)
            }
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
        if willRecognize, let image = model.ocrImage {
            recognize(image, action: model.actionType, autoQuery: true, preservingDeferred: wasOCRInProgress)
        } else if model.inputText.trim().isEmpty {
            results.reset()
            onInput?(.none)
        } else {
            start(model.inputText, action: model.actionType)
        }
    }

    func recognize(_ image: NSImage, action: ActionType, autoQuery: Bool, preservingDeferred: Bool = false) {
        let isNewImage = image !== model.ocrImage
        let wasOCRInProgress = isOCRStreamingInProgress
        if !wasOCRInProgress, !preservingDeferred {
            deferredExpansionServiceIDs.removeAll()
            deferredServiceUpdates.removeAll()
        }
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
        if !wasOCRInProgress, !hasAppendPrefix {
            refreshStaleEnabledServices(excluding: [])
        }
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
            if hasAppendPrefix, QueryURL.isOCRAppURL(text) { return }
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
        staleServiceUpdateIDs.removeAll()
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
    private var deferredExpansionServiceIDs: [String] = []
    private var deferredServiceUpdates: [String] = []
    private var staleServiceUpdateIDs: Set<String> = []

    private var hasAppendOCRPrefix: Bool {
        !(ocrPrefixText?.trim().isEmpty ?? true)
    }

    private var isOCROwningModel: Bool {
        isOCRStreamingInProgress || ocr.isPerformingStandaloneOCR || ocr.isAwaitingCombinedOCRSource
    }

    private func cancelPendingOCR(clearDeferredActions: Bool = true) {
        isOCRStreamingInProgress = false
        ocrRestoreSnapshot = nil
        if clearDeferredActions {
            deferredExpansionServiceIDs.removeAll()
            deferredServiceUpdates.removeAll()
        }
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
        resumeInterruptedCombined: Bool = true,
        deferredExpansions: [String] = [],
        deferredUpdates: [String] = []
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
        resumeRestoredOCRWork(
            snapshot: snapshot, resumeInterruptedCombined: resumeInterruptedCombined,
            deferredExpansions: deferredExpansions, deferredUpdates: deferredUpdates
        )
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
}

extension QuerySession {
    private func finishRecognition(
        _ error: Error?,
        growth: ResultGrowth,
        autoQuery: Bool,
        combined: StreamService?,
        appendContext: AppendOCRContext?
    ) {
        isOCRStreamingInProgress = false
        ocrRestoreSnapshot = nil
        let deferredExpansions = deferredExpansionServiceIDs
        deferredExpansionServiceIDs.removeAll()
        let deferredUpdates = deferredServiceUpdates
        deferredServiceUpdates.removeAll()
        onLoading?(false)
        let restoreIfAppending = {
            guard let appendContext else { return }
            self.restoreOCRAppendState(
                from: appendContext.snapshot,
                deferredExpansions: deferredExpansions, deferredUpdates: deferredUpdates
            )
        }
        if (error as? CocoaError)?.code == .userCancelled {
            restoreIfAppending()
            return
        }
        AnalyticsService.logEvent(withName: "ocr", parameters: [
            "detectedLanguage": model.detectedLanguage.rawValue, "actionType": model.actionType.rawValue,
        ])
        if let error {
            restoreIfAppending()
            AppToast.showOCRError(error, on: screen)
            return
        }
        let ocrText = model.inputText
        if appendContext != nil, ocrText.trim().isEmpty || QueryURL.isOCRAppURL(ocrText) {
            restoreIfAppending()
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
            if model.canQueryText {
                replayDeferredWithoutAutoQuery(
                    serviceUpdates: deferredUpdates,
                    expansionIDs: deferredExpansions,
                    isAppend: appendContext != nil
                )
            }
            return
        }
        if QueryURL.isOCRAppURL(ocrText) {
            return
        }
        guard autoQuery else {
            replayDeferredWithoutAutoQuery(
                serviceUpdates: deferredUpdates,
                expansionIDs: deferredExpansions,
                isAppend: appendContext != nil
            )
            return
        }
        if let combined, combined.canReuseOCRTranslation(for: model) {
            refreshStaleEnabledServices(excluding: deferredUpdates + [combined.serviceTypeWithUniqueIdentifier()])
            let prepared = prepareExplicitRows(
                serviceUpdates: deferredUpdates,
                expansionIDs: deferredExpansions,
                excluding: combined
            )
            run(reusing: combined)
            startExplicitRows(prepared)
        } else {
            start(
                model.inputText,
                action: model.actionType,
                continuingOCR: true,
                forcedServiceIDs: deferredUpdates,
                deferredExpansionIDs: deferredExpansions
            )
        }
    }

    func updateService(_ identifier: String, autoQuery: Bool) {
        if isOCROwningModel, autoQuery {
            if !deferredServiceUpdates.contains(identifier) {
                deferredServiceUpdates.append(identifier)
            }
            staleServiceUpdateIDs.insert(identifier)
            results.update(identifier, autoQuery: false)
            return
        }
        if autoQuery {
            staleServiceUpdateIDs.remove(identifier)
            deferredServiceUpdates.removeAll { $0 == identifier }
            deferredExpansionServiceIDs.removeAll { $0 == identifier }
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
            let serviceID = row.service.serviceTypeWithUniqueIdentifier()
            deferredExpansionServiceIDs.removeAll { $0 == serviceID }
            let retryOCRImage = row.result.combinedOCRRetryRequiresImage && row.result.queryText == model.queryText
                ? model.ocrImage : nil
            if staleServiceUpdateIDs.remove(serviceID) != nil {
                deferredServiceUpdates.removeAll { $0 == serviceID }
                if let retryOCRImage {
                    results.update(serviceID, autoQuery: true, startQuery: false)
                    recognize(retryOCRImage, action: model.actionType, autoQuery: true)
                    return
                }
                let prepared = prepareExplicitRows(serviceUpdates: [serviceID], expansionIDs: [])
                guard !prepared.isEmpty else { return }
                afterDetection { [weak self] in
                    guard let self, !isOCROwningModel else { return }
                    startExplicitRows(prepared)
                }
            } else if let retryOCRImage {
                row.service.enabledQuery = true
                recognize(retryOCRImage, action: model.actionType, autoQuery: true)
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

    private func resumeRestoredOCRWork(
        snapshot: OCRRestoreSnapshot,
        resumeInterruptedCombined: Bool,
        deferredExpansions: [String],
        deferredUpdates: [String]
    ) {
        let activeUpdates = deferredUpdates.filter { id in
            results.rows.first(where: { $0.service.serviceTypeWithUniqueIdentifier() == id })?
                .service.enabledQuery == true
        }
        let updatedIDs = Set(activeUpdates)
        let interruptedIDs = resumeInterruptedCombined
            ? Set(snapshot.interruptedCombinedServiceIDs).subtracting(updatedIDs)
            : []
        let rowsToResume = interruptedIDs.isEmpty ? [] : results.rows.filter {
            interruptedIDs.contains($0.service.serviceTypeWithUniqueIdentifier())
                && $0.service.enabledQuery && $0.isExpanded
        }
        let resumedIDs = Set(rowsToResume.map { ObjectIdentifier($0) })
        let expansionIDs = Set(deferredExpansions)
        var startedExplicit = activeUpdates.isEmpty
            ? []
            : prepareExplicitRows(serviceUpdates: activeUpdates, expansionIDs: [])
        let startedRowIDs = Set(startedExplicit.map { ObjectIdentifier($0.0) })
        let currentRows = results.rows
        for row in currentRows where expansionIDs.contains(row.service.serviceTypeWithUniqueIdentifier())
            && !resumedIDs.contains(ObjectIdentifier(row))
            && !startedRowIDs.contains(ObjectIdentifier(row))
            && row.service.enabledQuery
            && !row.result.isCombinedOCRInProgress {
            let serviceID = row.service.serviceTypeWithUniqueIdentifier()
            if staleServiceUpdateIDs.remove(serviceID) != nil {
                results.update(serviceID, autoQuery: true, startQuery: false)
                if model.canQueryText,
                   let updatedRow = results.rows
                       .first(where: { $0.service.serviceTypeWithUniqueIdentifier() == serviceID }) {
                    updatedRow.expandManually()
                    updatedRow.service.enabledQuery = true
                    results.onRefresh?(updatedRow, .none)
                    startedExplicit.append((updatedRow, updatedRow.result.revision))
                }
            } else if results.prepareExpansion(row) {
                row.expandManually()
                results.onRefresh?(row, .none)
                startedExplicit.append((row, row.result.revision))
            }
        }
        if !rowsToResume.isEmpty || !startedExplicit.isEmpty {
            afterDetection { [weak self] in
                guard let self, !isOCROwningModel else { return }
                for row in rowsToResume
                    where results.contains(row) && row.service.enabledQuery && row.isExpanded {
                    results.retry(row)
                }
                startExplicitRows(startedExplicit)
            }
        } else if model.needDetectLanguage, model.canQueryText {
            detect()
        }
    }

    private func refreshStaleEnabledServices(excluding excludedIDs: [String]) {
        guard !staleServiceUpdateIDs.isEmpty else { return }
        let excluded = Set(excludedIDs)
        let staleRefresh = results.rows
            .filter { $0.service.enabledQuery }
            .map { $0.service.serviceTypeWithUniqueIdentifier() }
            .filter { staleServiceUpdateIDs.contains($0) && !excluded.contains($0) }
        for id in staleRefresh {
            staleServiceUpdateIDs.remove(id)
            results.update(id, autoQuery: true, startQuery: false)
        }
    }

    private func replayDeferredWithoutAutoQuery(
        serviceUpdates: [String],
        expansionIDs: [String],
        isAppend: Bool
    ) {
        if isAppend { results.reset() }
        let prepared = prepareExplicitRows(serviceUpdates: serviceUpdates, expansionIDs: expansionIDs)
        if !prepared.isEmpty {
            afterDetection { [weak self] in
                guard let self, !isOCROwningModel else { return }
                startExplicitRows(prepared)
            }
        } else if isAppend, model.needDetectLanguage {
            detect()
        }
    }

    private func prepareExplicitRows(
        serviceUpdates: [String],
        expansionIDs: [String],
        excluding excludedService: QueryService? = nil
    )
        -> [(ResultRowState, UInt)] {
        var prepared: [(ResultRowState, UInt)] = []
        for id in serviceUpdates where id != excludedService?.serviceTypeWithUniqueIdentifier() {
            staleServiceUpdateIDs.remove(id)
            results.update(id, autoQuery: true, startQuery: false)
            if model.canQueryText,
               let row = results.rows.first(where: { $0.service.serviceTypeWithUniqueIdentifier() == id }) {
                row.expandManually()
                row.service.enabledQuery = true
                results.onRefresh?(row, .none)
                prepared.append((row, row.result.revision))
            }
        }
        let expansionSet = Set(expansionIDs)
        let alreadyPrepared = Set(prepared.map { ObjectIdentifier($0.0) })
        var toggled = false
        for row in results.rows where expansionSet.contains(row.service.serviceTypeWithUniqueIdentifier())
            && !alreadyPrepared.contains(ObjectIdentifier(row))
            && row.service !== excludedService {
            row.expandManually()
            row.service.enabledQuery = true
            if !row.result.isCombinedOCRInProgress, results.prepareExpansion(row) {
                row.expandManually()
                prepared.append((row, row.result.revision))
            }
            results.onRefresh?(row, .none)
            toggled = true
        }
        if toggled { onToggle?() }
        return prepared
    }

    private func startExplicitRows(_ rows: [(ResultRowState, UInt)]) {
        for (row, generation) in rows {
            guard row.isExpanded, row.service.enabledQuery, results.contains(row),
                  row.result.revision == generation, !row.result.isCombinedOCRInProgress,
                  !row.result.hasShowingResult, !row.result.isLoading else { continue }
            results.start(row)
        }
    }

    private func toggle(_ row: ResultRowState) {
        guard results.contains(row) else { return }
        row.service.enabledQuery = row.isExpanded
        let serviceID = row.service.serviceTypeWithUniqueIdentifier()
        if !row.isExpanded {
            deferredExpansionServiceIDs.removeAll { $0 == serviceID }
            deferredServiceUpdates.removeAll { $0 == serviceID }
        }
        if isOCROwningModel {
            if row.isExpanded {
                if !deferredExpansionServiceIDs.contains(serviceID) { deferredExpansionServiceIDs.append(serviceID) }
                if staleServiceUpdateIDs.contains(serviceID), !deferredServiceUpdates.contains(serviceID) {
                    deferredServiceUpdates.append(serviceID)
                }
            }
        }
        if row.isExpanded, !isOCROwningModel, !row.result.isCombinedOCRInProgress,
           staleServiceUpdateIDs.remove(serviceID) != nil {
            deferredExpansionServiceIDs.removeAll { $0 == serviceID }
            deferredServiceUpdates.removeAll { $0 == serviceID }
            let prepared = prepareExplicitRows(serviceUpdates: [serviceID], expansionIDs: [])
            onToggle?()
            guard !prepared.isEmpty else { return }
            afterDetection { [weak self] in
                guard let self, !isOCROwningModel else { return }
                startExplicitRows(prepared)
            }
            return
        }
        let needsQuery = row.isExpanded && !isOCROwningModel
            && !row.result.isCombinedOCRInProgress && results.prepareExpansion(row)
        if needsQuery {
            deferredExpansionServiceIDs.removeAll { $0 == serviceID }
        }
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
