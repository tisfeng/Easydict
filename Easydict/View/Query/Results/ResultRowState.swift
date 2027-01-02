//
//  ResultRowState.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults

/// Window-local state for a service. Table rows may be recycled while a query is still running.
@MainActor
final class ResultRowState {
    // MARK: Lifecycle

    init(service: QueryService, onlyService: Bool) {
        self.service = service
        self.onlyService = onlyService
        if service.result == nil { service.resetServiceResult() }
        synchronize()
    }

    // MARK: Internal

    let service: QueryService
    var onChange: (() -> ())?
    var onQuery: ((String) -> ())?
    var onReplace: (() -> ())?
    var onRetry: (() -> ())?
    var onToggle: (() -> ())?
    var isExpanded = false
    private(set) var wasManuallyExpanded = false
    var height: CGFloat = ResultCardView.headerHeight
    private(set) var document: DictionaryDocument?
    private(set) var showReplacement = false
    private(set) var dictionaryFailed = false
    private(set) var addedToAnki = false
    let player = PronunciationPlayer()

    var result: QueryResult { service.result }

    var markdown: Bool { markdownOverride ?? Defaults[.enableMarkdownRendering] }
    var usesDictionary: Bool {
        let type = service.serviceType()
        return type == .appleDictionary || type == .mDict
    }

    var showingDictionary: Bool {
        usesDictionary && isExpanded && result.htmlString?.isEmpty == false && !dictionaryFailed
    }

    var awaitingDictionary: Bool {
        showingDictionary && (document?.scrollHeight ?? 0) == 0
    }

    var showsContent: Bool {
        isExpanded && result.hasShowingResult && !awaitingDictionary
    }

    var documentHeight: CGFloat {
        guard let document, document.scrollHeight > 0 else { return 0 }
        let layout = QueryWindowMetrics.shared
        guard let screen = document.view.window?.screen ?? layout.screen else { return 0 }
        var maximum = screen.visibleFrame.height * 0.55
        if onlyService {
            maximum = max(maximum, layout.maximum(on: screen).height - ResultToolbarView.height)
        }
        return ceil(min(maximum, document.scrollHeight))
    }

    /// Services can reset and reuse the same result object even for identical queries.
    func synchronize() {
        let current = service.updateResultLock.withLock { result.revision }
        guard revision != current || boundResult !== result else { return }
        revision = current
        didProcessCompletion = false
        boundResult = result
        document?.reset()
        stopPlayback()
        isExpanded = false
        wasManuallyExpanded = false
        height = ResultCardView.headerHeight
        dictionaryFailed = false
        markdownOverride = nil
        pendingCopy = false
        addedToAnki = false
        let actions: [ActionType] = [.autoSelectQuery, .shortcutQuery, .invokeQuery]
        showReplacement = actions.contains(result.queryModel.actionType)
            && !result.queryModel.isAppendedQuery
            && !result.queryModel.isReplacementInvalidated
            && EventMonitor.shared.isSelectedTextEditable
    }

    func beginRequest() {
        didProcessCompletion = false
        isExpanded = true
        result.queryText = service.queryModel.queryText
        result.isLoading = true
    }

    /// Queued stream callbacks share one mutable result and can all observe its final state.
    func consumeCompletion() -> Bool {
        guard !didProcessCompletion, !service.isStream() || result.isStreamFinished,
              result.error == nil, !result.isCombinedOCRFailure else { return false }
        didProcessCompletion = true
        return true
    }

    func toggle() {
        synchronize()
        guard result.isCombinedOCRInProgress || result.hasShowingResult || !result.queryModel.queryText.isEmpty
        else { return }
        isExpanded.toggle()
        if isExpanded {
            wasManuallyExpanded = true
        } else {
            stopPlayback()
            document?.view.removeFromSuperview()
        }
        onToggle?()
    }

    func stop() {
        result.queryModel.stopServiceRequest(result.serviceTypeWithUniqueIdentifier)
        result.isStreamFinished = true
        result.isLoading = false
        onChange?()
    }

    func disableReplacement() {
        showReplacement = false
    }

    func expandManually() {
        isExpanded = true
        wasManuallyExpanded = true
    }

    func toggleMarkdown() {
        markdownOverride = !markdown
        onChange?()
    }

    func playTranslation() {
        guard let text = result.copiedText, !text.isEmpty else { return }
        let language = service.serviceType() == .openAI ? result.to : AppleService.shared.detectTextSync(text)
        let config = AppConfiguration.shared
        let accent = language == .english ? (config.pronunciation == .uk ? "uk" : "us") : nil
        let tts = QueryServiceFactory.shared.service(withTypeId: config.defaultTTSServiceType.rawValue)
        player.play(text, language: language, accent: accent, service: tts)
    }

    func pronounce(_ item: WordPhonetic, with player: PronunciationPlayer) {
        if pronunciation !== player { pronunciation?.stop() }
        pronunciation = player
        player.play(item, service: service)
    }

    func stopPlayback() {
        player.stop()
        pronunciation?.stop()
        pronunciation = nil
    }

    func addToAnki() {
        guard !addedToAnki else { return }
        addedToAnki = true
        let point = NSEvent.mouseLocation
        AnkiConnectClient.shared.addNote(with: result) { [weak self, weak result, revision] success, message in
            if let self, result === self.result, revision == self.revision, isCurrent {
                addedToAnki = success
                onChange?()
            }
            AppToast.banner(message, kind: success ? .success : .error, near: point)
        }
    }

    func copyWhenReady() {
        synchronize()
        if let text = result.copiedText, !text.isEmpty {
            text.copyToPasteboard()
        } else if usesDictionary, result.htmlString?.isEmpty == false {
            pendingCopy = true
        }
    }

    func dictionaryView(width: CGFloat) -> NSView? {
        guard showingDictionary, let html = result.htmlString else { return nil }
        let page = document ?? DictionaryDocument()
        document = page
        page.onHeight = { [weak self, weak page] height in
            guard let self, let page, accepts(page, html: html) else { return }
            // The document reports a given height only once, even if the row is folded.
            result.isLoading = false
            if isExpanded, height > documentHeight, page.view.frame.height == 0 {
                page.view.evaluateJavaScript(
                    "window.scrollTo(0,1); setTimeout(() => window.scrollTo(0,0),0);",
                    completionHandler: nil
                )
            }
            onChange?()
        }
        page.onText = { [weak self, weak page] text in
            guard let self, let page, accepts(page, html: html) else { return }
            result.copiedText = text
            result.translatedResults = [text]
            if pendingCopy {
                pendingCopy = false
                text.copyToPasteboard()
            }
            onChange?()
        }
        page.onLink = { [weak self, weak page] word in
            guard let self, let page, accepts(page, html: html), isExpanded else { return }
            onQuery?(word)
        }
        page.onFailure = { [weak self, weak page] in
            guard let self, let page, accepts(page, html: html) else { return }
            dictionaryFailed = true
            result.isLoading = false
            onChange?()
        }
        page.render(html, width: max(1, width - 4), needsText: result.copiedText?.isEmpty != false)
        return page.view
    }

    func invalidateDocumentSize() {
        document?.invalidateSize()
    }

    func discardDocument() {
        document?.discard()
        document = nil
    }

    // MARK: Private

    private let onlyService: Bool
    private var didProcessCompletion = false
    private var revision: UInt?
    private weak var boundResult: QueryResult?
    private var markdownOverride: Bool?
    private var pendingCopy = false
    private var pronunciation: PronunciationPlayer?

    private var isCurrent: Bool {
        boundResult === result && service.updateResultLock.withLock { revision == result.revision }
    }

    private func accepts(_ page: DictionaryDocument, html: String) -> Bool {
        document === page && isCurrent && result.htmlString == html
    }
}
