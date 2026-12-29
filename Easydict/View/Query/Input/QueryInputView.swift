//
//  QueryInputView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults

/// Owns editor interaction. The query session decides when to detect, translate, retry or cancel OCR.
final class QueryInputView: NSView, NSTextViewDelegate {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        updateBackground()
        addSubview(scroll)
        addSubview(toolbar)
        addSubview(loading)
        scroll.frame = bounds
        textView.delegate = self
        suggestions.selectionHandler = { [weak self] word in
            guard let self else { return }
            cancelAutoQuery()
            textView.replaceInput(word)
            inputChanged()
            enterActionBlock?(word)
        }
        suggestions.fillHandler = { [weak self] word in
            guard let self else { return }
            cancelAutoQuery()
            textView.replaceInput(word)
            inputChanged()
            textView.setSelectedRange(NSRange(location: word.utf16.count, length: 0))
        }
        suggestions.isComposing = { [weak self] in self?.textView.hasMarkedText() ?? false }
        textView.updateTextBlock = { [weak self] _ in self?.inputChanged() }
        textView.pasteTextBlock = { [weak self] text in
            guard let self else { return }
            highlightAllLinks()
            // Pasting has its own preference and cancels the typing debounce.
            cancelAutoQuery()
            if AppConfiguration.shared.autoQueryPastedText { suggestions.hide() }
            pasteTextBlock?(text)
        }
        toolbar.audio.playAudioBlock = { [weak self] in
            guard let self else { return }
            playAudioBlock?(textView.string)
        }
        toolbar.copyButton.clickBlock = { [weak self] _ in
            guard let self else { return }
            copyTextBlock?(textView.string)
        }
        toolbar.clear.clickBlock = { [weak self] _ in
            guard let self else { return }
            clearBlock?(textView.string)
        }
        toolbar.markdown.clickAction = { [weak self] in self?.toggleFormulaPreview() }
        toolbar.language.onLanguageChange = { [weak self] language in
            guard let self, let model = queryModel else { return }
            model.rememberSourceLanguage(language)
            selectedLanguageBlock?(language)
        }
        self.markdownObserver = Defaults.observe(.enableMarkdownRendering, options: []) { [weak self] _ in
            Task { @MainActor in self?.refreshPreview() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { pendingQuery?.cancel() }

    // MARK: Internal

    static let toolbarHeight: CGFloat = 32

    var enterActionBlock: ((String) -> ())?
    var pasteTextBlock: ((String) -> ())?
    var playAudioBlock: ((String) -> ())?
    var copyTextBlock: ((String) -> ())?
    var clearBlock: ((String) -> ())?
    var selectedLanguageBlock: ((TranslationLanguage) -> ())?
    var updateInputTextBlock: ((String, CGFloat) -> ())?

    var windowType: QueryWindowType = .fixed {
        didSet { textView.customParagraphSpacing = windowType == .mini ? CGFloat(Float.leastNormalMagnitude) : 0 }
    }

    var queryModel: QueryModel? {
        didSet {
            guard let model = queryModel else { return }
            if model !== oldValue || model.inputText.isEmpty { scroll.resetPreview() }
            if model.inputText != textView.string, loading.isHidden,
               model.inputText.isEmpty || !textView.hasMarkedText() {
                if model.inputText.isEmpty { cancelAutoQuery() }
                suggestions.hide()
                textView.replaceInput(model.inputText)
                inputChanged()
            } else {
                refreshPresentation()
            }
        }
    }

    var textView: QueryEditor { scroll.editor }
    var visibleTextView: NSTextView { scroll.visibleTextView }
    var audioButton: AudioButton { toolbar.audio }
    var placeholderText: String = "" { didSet { textView.placeholder = placeholderText } }
    var clearButtonHidden = true { didSet { toolbar.clear.setFaded(clearButtonHidden) } }

    var heightOfQueryView: CGFloat {
        let layout = QueryWindowMetrics.shared
        let height = visibleTextView.measuredHeight(width: bounds.width)
        return ceil(min(max(height, layout.inputViewMinHeight(windowType)), layout.inputViewMaxHeight(windowType))) +
            Self.toolbarHeight
    }

    override func layout() {
        super.layout()
        let barHeight = Self.toolbarHeight
        toolbar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        scroll.frame = NSRect(x: 0, y: barHeight, width: bounds.width, height: max(0, bounds.height - barHeight))
        loading.frame = NSRect(x: 10, y: bounds.height - 35, width: 52, height: 30)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    func updateTextAndParagraphStyle(_ text: String) {
        cancelAutoQuery()
        suggestions.hide()
        textView.updateTextAndParagraphStyle(text)
    }

    func startLoadingAnimation(_ active: Bool) {
        // Typing or pasting while the first OCR segment is pending supersedes the request.
        textView.placeholder = active ? "" : placeholderText
        loading.startLoading(active)
        if active {
            cancelAutoQuery()
            suggestions.hide()
            scroll.resetPreview()
            textView.replaceInput("")
            refreshPresentation()
        }
    }

    func enableStreamingFormulaPreview() {
        let wasPreviewing = scroll.isPreviewing
        scroll.previewFormulaIfNeeded()
        if wasPreviewing != scroll.isPreviewing { inputChanged() }
    }

    func resetFormulaPreview() {
        scroll.resetPreview()
        toolbar.markdown.markdownEnabled = false
    }

    @objc
    func toggleFormulaPreview() {
        scroll.togglePreview()
        inputChanged()
    }

    func highlightAllLinks() {
        guard let storage = textView.textStorage else { return }
        let text = storage.string
        let range = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.removeAttribute(.link, range: range)
        for match in Self.links?.matches(in: text, range: range) ?? [] {
            if let url = match.url { storage.addAttribute(.link, value: url, range: match.range) }
        }
    }

    func cancelAutoQuery() {
        pendingQuery?.cancel()
        pendingQuery = nil
    }

    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard scroll.canPreview else { return menu }
        let title = scroll.isPreviewing
            ? NSLocalizedString("query.formula.edit_source", comment: "")
            : NSLocalizedString("query.formula.show_preview", comment: "")
        let item = NSMenuItem(title: title, action: #selector(toggleFormulaPreview), keyEquivalent: "")
        item.target = self
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
        return menu
    }

    func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
        if NSApp.currentEvent?.modifierFlags.contains(.shift) != true, suggestions.handleCommand(selector) {
            if selector == #selector(NSResponder.moveUp(_:)) || selector == #selector(NSResponder.moveDown(_:)) {
                cancelAutoQuery()
            }
            return true
        }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            guard !view.hasMarkedText(),
                  NSApp.currentEvent?.modifierFlags.contains(.shift) != true else { return false }
            cancelAutoQuery()
            suggestions.hide()
            enterActionBlock?(textView.string)
        case #selector(NSResponder.cancelOperation(_:)):
            QueryWindowManager.shared.closeWindowOrExitScreenshot()
        default:
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        if queryModel?.ocrImage != nil { startLoadingAnimation(false) }
        queryModel?.actionType = .inputQuery
        queryModel?.needDetectLanguage = true
        inputChanged()
        cancelAutoQuery()
        if textView.hasMarkedText() { suggestions.hide() }
        suggestions.textDidChange(textView.string)
        guard AppConfiguration.shared.autoQueryWhenTextChanged else { return }
        pendingQuery = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, !textView.hasMarkedText(), !textView.string.trim().isEmpty else { return }
            suggestions.hide()
            enterActionBlock?(textView.string)
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        // Starting IME composition can change the selection without firing textDidChange.
        if textView.hasMarkedText(), suggestions.isVisible {
            suggestions.hide()
        }
    }

    func textDidEndEditing(_ notification: Notification) {
        suggestions.hide()
        cancelAutoQuery()
    }

    // MARK: Private

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private let scroll = QueryTextScrollView(frame: .zero)
    private let toolbar = QueryInputToolbar(frame: .zero)
    private let loading = LoadingDotsView(frame: .zero)
    private lazy var suggestions = WordSuggestionController(anchorView: self)
    private var pendingQuery: Task<(), Never>?
    private var markdownObserver: Defaults.Observation?

    private func refreshPresentation() {
        scroll.updateContent()
        toolbar.refresh(model: queryModel, scroll: scroll)
    }

    private func inputChanged() {
        refreshPresentation()
        updateInputTextBlock?(textView.string, heightOfQueryView)
    }

    private func refreshPreview() {
        let previewing = scroll.isPreviewing
        refreshPresentation()
        if previewing != scroll.isPreviewing {
            updateInputTextBlock?(textView.string, heightOfQueryView)
        }
    }

    private func updateBackground() {
        layer?.backgroundColor = queryColors.input.cgColor
    }
}
