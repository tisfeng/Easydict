//
//  ResultRowState.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import NaturalLanguage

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
    private(set) var isRunningPluginAction = false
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

    static func classifyQueryType(text: String, hasDictionaryEntry: Bool = false) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "sentence" }
        if trimmed.contains(where: \.isNewline) {
            return "paragraph"
        }
        if hasDictionaryEntry {
            return "word"
        }
        let sentencePunctuation = CharacterSet(charactersIn: ".!?。！？,，;；:")
        if trimmed.rangeOfCharacter(from: sentencePunctuation) != nil {
            return "sentence"
        }
        if trimmed.contains(where: \.isWhitespace) {
            return "sentence"
        }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = trimmed
        var wordCount = 0
        tokenizer.enumerateTokens(in: trimmed.startIndex ..< trimmed.endIndex) { _, _ in
            wordCount += 1
            return wordCount <= 1
        }
        return wordCount <= 1 ? "word" : "sentence"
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
        isRunningPluginAction = false
        let actions: [ActionType] = [.autoSelectQuery, .shortcutQuery, .invokeQuery]
        showReplacement = actions.contains(result.queryModel.actionType) && EventMonitor.shared.isSelectedTextEditable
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

    func makePluginActionContext() -> PluginActionContext {
        let queryText = result.queryText.isEmpty ? result.queryModel.queryText : result.queryText
        let fromCode = result.from == .auto ? "auto" : result.from.code
        let toLanguage = result.to == .auto ? result.queryModel.queryTargetLanguage : result.to
        let toCode = toLanguage == .auto ? "en" : toLanguage.code
        let hasDictionaryEntry = result.dictionaryEntry != nil || result.isDictionaryDefinition
        let queryType = Self.classifyQueryType(text: queryText, hasDictionaryEntry: hasDictionaryEntry)
        let isWord = queryType == "word"
        let query = PluginTranslateQuery(
            text: queryText,
            from: fromCode,
            to: toCode,
            context: PluginQueryContext(
                isWord: isWord,
                appLocale: Locale.current.identifier
            )
        )
        let rawTranslated = result.translatedText ?? result.copiedText
        let snapshot: PluginActionResultSnapshot? = rawTranslated.flatMap { text in
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : PluginActionResultSnapshot(
                    text: text,
                    detectedLanguage: result.from == .auto ? nil : result.from.code,
                    serviceType: service.serviceType().rawValue
                )
        }
        return PluginActionContext(query: query, result: snapshot, queryType: queryType)
    }

    func availablePluginActions() -> [PluginMatchedAction] {
        PluginActionDispatcher.shared.availableActions(for: makePluginActionContext())
    }

    func executePluginAction(_ matched: PluginMatchedAction) {
        guard !isRunningPluginAction else { return }
        isRunningPluginAction = true
        onChange?()

        let context = makePluginActionContext()
        let point = NSEvent.mouseLocation
        let currentResult = result
        let currentRevision = revision

        Task { @MainActor [weak self, weak currentResult] in
            defer {
                if let self, currentResult === self.result, currentRevision == self.revision, self.isCurrent {
                    self.isRunningPluginAction = false
                    self.onChange?()
                }
            }
            do {
                let outcome = try await PluginActionDispatcher.shared.execute(
                    pluginID: matched.pluginID,
                    actionID: matched.action.id,
                    context: context
                )
                if let message = outcome.message?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !message.isEmpty {
                    AppToast.banner(message, kind: outcome.ok ? .success : .error, near: point)
                }
            } catch is CancellationError {
                return
            } catch {
                AppToast.banner(error.localizedDescription, kind: .error, near: point)
            }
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
