//
//  QueryTextScrollView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Combine

/// Switches between editable source and rendered formulas without losing the original selection.
final class QueryTextScrollView: NSScrollView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        editor.autoresizingMask = [.height, .width]
        editor.allowsUndo = true
        editor.textContainerInset = NSSize(width: 6, height: 8)
        editor.frame = contentView.bounds
        documentView = editor
        updateFont()
        self.fontSubscription = NotificationCenter.default.publisher(for: .didChangeFontSize)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateFont() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    let editor = QueryEditor(frame: .zero)
    private(set) var canPreview = false

    var visibleTextView: NSTextView {
        documentView as? NSTextView ?? editor
    }

    var isPreviewing: Bool {
        visibleTextView !== editor
    }

    func updateContent() {
        canPreview = AppConfiguration.shared.enableMarkdownRendering && MarkdownLabel.containsMarkdown(editor.string)
        if !canPreview {
            resetPreview()
        } else if isPreviewing {
            preview?.text = editor.string
        }
    }

    func togglePreview() {
        guard canPreview else { return }
        chosePresentation = true
        showPreview(!isPreviewing)
    }

    func previewFormulaIfNeeded() {
        guard !chosePresentation, canPreview, MarkdownLabel.containsMath(editor.string) else { return }
        chosePresentation = true
        showPreview(true)
    }

    func resetPreview() {
        chosePresentation = false
        if isPreviewing { showPreview(false) }
    }

    // MARK: Private

    private var preview: MarkdownLabel?
    private var chosePresentation = false
    private var fontSubscription: AnyCancellable?

    private func updateFont() {
        editor.updateFont(.systemFont(ofSize: 14 * AppConfiguration.shared.fontSizeRatio))
        preview?.font = editor.font
    }

    private func showPreview(_ show: Bool) {
        let focused = window?.firstResponder === visibleTextView
        let next: NSTextView
        if show {
            let label = preview ?? MarkdownLabel(frame: contentView.bounds)
            label.delegate = editor.delegate
            label.isSelectable = true
            label.isVerticallyResizable = true
            label.textContainer?.widthTracksTextView = true
            label.textContainerInset = editor.textContainerInset
            label.font = editor.font
            label.text = editor.string
            preview = label
            next = label
        } else {
            next = editor
        }
        next.frame = contentView.bounds
        documentView = next
        next.scrollRangeToVisible(NSRange(location: show ? 0 : next.selectedRange().location, length: 0))
        if focused || show { window?.makeFirstResponder(next) }
    }
}
