//
//  QueryInputView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults

/// Owns editor interaction. The query session decides when to detect, translate, retry or cancel OCR.
@objc(EZQueryView)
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
        textView.updateTextBlock = { [weak self] _ in self?.inputChanged() }
        textView.pasteTextBlock = { [weak self] text in
            guard let self else { return }
            highlightAllLinks()
            // Pasting has its own preference and cancels the typing debounce.
            cancelAutoQuery()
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
            model.needDetectLanguage = false
            let text = textView.string.trim()
            if !text.isEmpty, model.ocrImage == nil {
                model.specifiedTextLanguageDict[text] = language
            }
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

    @objc static let toolbarHeight: CGFloat = 32

    @objc var enterActionBlock: ((String) -> ())?
    @objc var pasteTextBlock: ((String) -> ())?
    @objc var playAudioBlock: ((String) -> ())?
    @objc var copyTextBlock: ((String) -> ())?
    @objc var clearBlock: ((String) -> ())?
    @objc var selectedLanguageBlock: ((Language) -> ())?
    @objc var updateInputTextBlock: ((String, CGFloat) -> ())?

    @objc var windowType: EZWindowType = .fixed {
        didSet { textView.customParagraphSpacing = windowType == .mini ? CGFloat(Float.leastNormalMagnitude) : 0 }
    }

    @objc var queryModel: QueryModel? {
        didSet {
            guard let model = queryModel else { return }
            if model !== oldValue || model.inputText.isEmpty { scroll.resetPreview() }
            if model.inputText != textView.string, loading.isHidden,
               model.inputText.isEmpty || !textView.hasMarkedText() {
                if model.inputText.isEmpty { cancelAutoQuery() }
                textView.replaceInput(model.inputText)
                inputChanged()
            } else {
                refreshPresentation()
            }
        }
    }

    @objc var textView: QueryEditor { scroll.editor }
    @objc var visibleTextView: NSTextView { scroll.visibleTextView }
    @objc var audioButton: AudioButton { toolbar.audio }
    @objc var placeholderText: String = "" { didSet { textView.placeholder = placeholderText } }
    @objc var clearButtonHidden = true { didSet { toolbar.clear.setFaded(clearButtonHidden) } }

    @objc var heightOfQueryView: CGFloat {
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

    @objc
    func startLoadingAnimation(_ active: Bool) {
        // Typing or pasting while the first OCR segment is pending supersedes the request.
        textView.placeholder = active ? "" : placeholderText
        loading.startLoading(active)
        if active {
            cancelAutoQuery()
            scroll.resetPreview()
            textView.replaceInput("")
            refreshPresentation()
        }
    }

    @objc
    func enableStreamingFormulaPreview() {
        let wasPreviewing = scroll.isPreviewing
        scroll.previewFormulaIfNeeded()
        if wasPreviewing != scroll.isPreviewing { inputChanged() }
    }

    @objc
    func resetFormulaPreview() {
        scroll.resetPreview()
        toolbar.markdown.markdownEnabled = false
    }

    @objc
    func toggleFormulaPreview() {
        scroll.togglePreview()
        inputChanged()
    }

    @objc
    func scrollToEndOfTextView() {
        visibleTextView.scrollToEndOfDocument(nil)
    }

    @objc
    func highlightAllLinks() {
        guard let storage = textView.textStorage else { return }
        let text = storage.string
        let range = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.removeAttribute(.link, range: range)
        guard QueryCommand(text) == nil else { return }
        for match in Self.links?.matches(in: text, range: range) ?? [] {
            if let url = match.url { storage.addAttribute(.link, value: url, range: match.range) }
        }
    }

    @objc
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
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            guard !view.hasMarkedText(),
                  NSApp.currentEvent?.modifierFlags.contains(.shift) != true else { return false }
            cancelAutoQuery()
            enterActionBlock?(textView.string)
        case #selector(NSResponder.cancelOperation(_:)):
            EZWindowManager.shared().closeWindowOrExitSreenshot()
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
        guard MyConfiguration.shared.autoQueryWhenTextChanged else { return }
        pendingQuery = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, !textView.hasMarkedText(), !textView.string.trim().isEmpty else { return }
            enterActionBlock?(textView.string)
        }
    }

    func textDidEndEditing(_ notification: Notification) {
        cancelAutoQuery()
    }

    // MARK: Private

    private static let links = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private let scroll = QueryTextScrollView(frame: .zero)
    private let toolbar = QueryInputToolbar(frame: .zero)
    private let loading = LoadingDotsView(frame: .zero)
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
        layer?.backgroundColor = (isDarkMode ? NSColor.ez_queryViewBgDark() : NSColor.ez_queryViewBgLight()).cgColor
    }
}
