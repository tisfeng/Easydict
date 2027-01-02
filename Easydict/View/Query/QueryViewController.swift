//
//  QueryViewController.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Combine
import Defaults

/// Connects AppKit actions to a single window session. Services and row measurements
/// are owned by QueryResults and QueryTable respectively.
final class QueryViewController: NSViewController {
    // MARK: Lifecycle

    convenience init(windowType: QueryWindowType) {
        let services = ServiceStore.shared.enabledServices(windowType)
        self.init(session: QuerySession(windowType: windowType, services: services))
    }

    init(session: QuerySession) {
        self.session = session
        let type = session.windowType
        self.table = QueryTable(frame: QueryWindowMetrics.shared.frame(for: type), windowType: type)
        self.layout = QueryWindowLayout(table: table)
        super.init(nibName: nil, bundle: nil)
        bindSession()
        bindInput()
        observeConfiguration()
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    let session: QuerySession
    let table: QueryTable

    weak var baseQueryWindow: QueryWindow? {
        didSet {
            layout.window = baseQueryWindow
            session.screen = baseQueryWindow?.screen
        }
    }

    override func loadView() { view = table }

    override func viewWillAppear() {
        super.viewWillAppear()
        // An idle window may have released its WebViews while keeping the query and HTML.
        for row in session.results.rows where row.showingDictionary && row.document == nil {
            table.refresh(row, growth: .none)
        }
        layout.apply(animated: false)
        AnalyticsService.logWindowAppear(session.windowType)
    }

    func windowDidResize() { layout.windowDidResize() }

    func reset(for action: ActionType? = nil) {
        // A hidden window applies resize requests immediately. Measure once with the new input state.
        let resize = table.onResize
        if action != nil { table.onResize = nil }
        session.clear()
        reload()
        if let action { table.input.restoreCollapse(for: action) }
        table.onResize = resize
        layout.apply(animated: false)
    }

    func prepareInput(for action: ActionType) {
        // Showing retained results must preserve the original query action for OCR retries.
        let wasCollapsed = table.input.isCollapsed
        table.input.restoreCollapse(for: action)
        if table.input.isCollapsed != wasCollapsed { layout.apply(animated: false) }
    }

    func startQueryText(_ text: String?, actionType: ActionType) {
        guard let text else { return }
        if actionType == .invokeQuery { table.input.restoreCollapse(for: actionType) }
        session.screen = baseQueryWindow?.screen
        session.start(text, action: actionType)
    }

    func startOCRImage(_ image: NSImage, actionType: ActionType, autoQuery: Bool, captureScreen: NSScreen?) {
        session.screen = captureScreen ?? baseQueryWindow?.screen
        session.recognize(image, action: actionType, autoQuery: autoQuery)
    }

    func clearInput() { session.clearInput() }
    func clearAll() { session.clear() }
    func cancelAutoQuery() { table.input.cancelAutoQuery() }
    func togglePlayQueryText() { session.toggleAudio() }
    func toggleTranslationLanguages() { session.reverse() }
    func copyQueryText() { model.inputText.copyAndShowToast(true) }
    func copyFirstTranslatedText() { session.results.first?.result.copiedText?.copyAndShowToast(true) }

    func discardDictionaryWebViews() {
        for row in session.results.rows { row.discardDocument() }
    }

    func focusInputTextView() {
        guard let window = baseQueryWindow, table.input.window === window else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak window] in
            guard let self, let window, table.input.window === window else { return }
            let text = table.input.visibleTextView
            window.makeFirstResponder(text)
            if AppConfiguration.shared.selectQueryTextWhenWindowActivate, text === table.input.textView {
                text.setSelectedRange(NSRange(location: 0, length: text.string.utf16.count))
            }
        }
    }

    func updateQueryTextAndParagraphStyle(_ text: String, actionType: ActionType) {
        if actionType != .ocrQuery, actionType != .pasteboardOCR, actionType != .screenshotOCR {
            session.ocr.cancelOCR()
            table.input.startLoadingAnimation(false)
            table.input.resetFormulaPreview()
            model.ocrImage = nil
        }
        model.actionType = actionType
        table.input.textView.updateTextAndParagraphStyle(text)
        focusInputTextView()
    }

    func receiveTitlebarAction(_ action: TitlebarQuickAction) {
        switch action {
        case .addFavorite:
            QueryRecordManager.shared.addFavorite(for: model, result: session.results.currentTranslation)
        case .wordsSegmentation: session.edit(model.inputText.segmentWords())
        case .removeCommentBlockSymbols: session.edit(model.inputText.removingCommentBlockSymbols())
        case .replaceNewlineWithSpace: session.edit(model.inputText.replacingNewlinesWithWhitespace())
        }
    }

    // MARK: Private

    private let layout: QueryWindowLayout
    private var inputGrowth: ResultGrowth = .none
    private var subscriptions = Set<AnyCancellable>()

    private var model: QueryModel { session.model }

    private func bindSession() {
        session.results.onReload = { [weak self] in self?.reload() }
        session.results.onRefresh = { [weak self] row, growth in
            self?.table.refresh(row, growth: growth)
        }
        session.onToggle = { [weak self] in self?.layout.apply() }
        session.onReset = { [weak self] resetPreview in
            self?.layout.reset()
            if resetPreview { self?.table.input.resetFormulaPreview() }
            self?.table.input.cancelAutoQuery()
        }
        session.onLoading = { [weak self] loading in self?.table.input.startLoadingAnimation(loading) }
        session.onInput = { [weak self] growth in self?.updateInput(growth) }
        session.onOCRText = { [weak self] growth, final in
            guard let self else { return }
            updateInput(growth)
            inputGrowth = growth
            if final {
                updateQueryTextAndParagraphStyle(model.inputText, actionType: model.actionType)
                table.input.highlightAllLinks()
            }
            table.input.enableStreamingFormulaPreview()
            inputGrowth = .none
        }
    }

    private func bindInput() {
        let input = table.input
        input.onHeightChange = { [weak self] height in
            self?.table.updateInput(height: height, growth: .none)
        }
        input.audioButton.audioPlayer = session.player
        input.updateInputTextBlock = { [weak self] text, height in
            guard let self else { return }
            session.edit(text)
            table.updateInput(height: height, growth: inputGrowth)
        }
        input.enterActionBlock = { [weak self] text in
            guard let self else { return }
            startQueryText(text, actionType: model.actionType)
        }
        input.pasteTextBlock = { [weak self] text in
            guard let self, AppConfiguration.shared.autoQueryPastedText else { return }
            startQueryText(text, actionType: model.actionType)
        }
        input.playAudioBlock = { [weak self] _ in self?.togglePlayQueryText() }
        input.copyTextBlock = { $0.copyAndShowToast(true) }
        input.clearBlock = { [weak self] _ in self?.clearAll() }
        input.selectedLanguageBlock = { [weak self] language in
            guard let self, model.detectedLanguage != language else { return }
            let previous = model.detectedLanguage
            session.retry(language: language)
            table.language.queryModel = model
            AnalyticsService.logEvent(withName: "change_detected_language", parameters: [
                "autoDetect": previous.rawValue, "userSelect": language.rawValue,
            ])
        }
        table.language.enterActionBlock = { [weak self] source, target in
            guard let self else { return }
            model.userSourceLanguage = source
            model.userTargetLanguage = target
            session.retry(language: .auto)
        }
        table.language.toggleTranslationLanguagesBlock = { [weak self] in self?.session.reverse() }
    }

    private func updateInput(_ growth: ResultGrowth) {
        inputGrowth = growth
        table.input.clearButtonHidden = model.inputText.isEmpty && !session.results.rows.contains(where: \.isExpanded)
        table.input.queryModel = model
        table.language.queryModel = model
        inputGrowth = .none
    }

    private func reload() {
        table.reload(session.results.rows, model: model)
        updateInput(.none)
    }

    private func observeConfiguration() {
        let center = NotificationCenter.default
        for name in [Notification.Name.didChangeFontSize, .languagePreferenceChanged, .didChangeWindowConfiguration] {
            center.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self else { return }
                if let window = note.object as? QueryWindowType, window != session.windowType { return }
                reload()
            }.store(in: &subscriptions)
        }
        Defaults.publisher(keys: [.youdaoShowCollins, .youdaoShowExampleSentences], options: [])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                for row in session.results.rows where row.service.serviceType() == .youdao {
                    table.refresh(row, growth: .none)
                }
            }.store(in: &subscriptions)
        center.publisher(for: .maxWindowHeightSettingsChanged).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.layout.schedule() }.store(in: &subscriptions)
        center.publisher(for: .serviceHasUpdated).receive(on: DispatchQueue.main)
            .sink { [weak self] note in self?.servicesChanged(note) }.store(in: &subscriptions)
    }

    private func servicesChanged(_ note: Notification) {
        let info = note.userInfo
        let autoQuery = info?[UserInfoKey.autoQuery] as? Bool ?? false
        if let identifier = info?[UserInfoKey.serviceType] as? String, !identifier.isEmpty {
            session.results.update(identifier, autoQuery: autoQuery)
            return
        }
        let type = QueryWindowType(rawValue: info?[UserInfoKey.windowType] as? Int ?? QueryWindowType.none.rawValue)
        guard type == session.windowType || type == QueryWindowType.none else { return }
        let services = ServiceStore.shared.enabledServices(session.windowType)
        if type == session.windowType, !autoQuery {
            let current = session.results.services.map { $0.serviceTypeWithUniqueIdentifier() }
            let updated = services.map { $0.serviceTypeWithUniqueIdentifier() }
            guard current != updated else { return }
            // Standalone OCR owns no result row. Reordering translators must not cancel it.
            if session.ocr.isPerformingStandaloneOCR, Set(current) == Set(updated) {
                session.results.install(services)
                return
            }
        }
        session.reload(services, autoQuery: autoQuery)
    }
}
