//
//  QueryEditor.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Handles native text editing, including input methods and the plain-text paste policy.
final class QueryEditor: QueryMenuTextView {
    // MARK: Lifecycle

    override convenience init(frame frameRect: NSRect) {
        // Overriding draw(_:) for the placeholder can select TextKit 1, which
        // carries a previous query's fallback font into the next replacement.
        self.init(usingTextLayoutManager: true)
        frame = frameRect
    }

    override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        alignment = .natural
        textContainerInset = .zero
        font = .systemFont(ofSize: 14)
        isAutomaticLinkDetectionEnabled = true
        let checks: NSTextCheckingResult.CheckingType = [
            .orthography, .grammar, .date, .address, .link, .quote, .replacement,
            .correction, .phoneNumber, .transitInformation,
        ]
        enabledTextCheckingTypes = checks.rawValue
        updateParagraphStyle()
        updateColors()
        // TextKit 2 redraws its own layers for edits, including marked text.
        // Invalidate our placeholder when the editor becomes empty or receives its first text.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshPlaceholderVisibility(_:)),
            name: NSTextStorage.didProcessEditingNotification,
            object: textStorage
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    var pasteTextBlock: ((String) -> ())?
    var updateTextBlock: ((String) -> ())?

    var placeholder: String = "" {
        didSet { needsDisplay = true }
    }

    var customParagraphSpacing: CGFloat = 0 {
        didSet { updateParagraphStyle() }
    }

    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
        pasteTextBlock?(string)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        let board = NSPasteboard.general
        let plainText = board.string(forType: .string)
            ?? (board.readObjects(forClasses: [NSAttributedString.self])?.first as? NSAttributedString)?.string
        guard let content = plainText?.trim() else { return }
        let range = selectedRange()
        let replacesAll = range.length == string.utf16.count
        insertText(content, replacementRange: range)
        if replacesAll {
            updateParagraphStyle()
            updateTextBlock?(string)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, !hasMarkedText() else { return }
        let inset = textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0)
        let rect = NSRect(
            x: inset,
            y: textContainerOrigin.y,
            width: max(0, bounds.width - 2 * inset),
            height: bounds.height
        )
        (placeholder as NSString).draw(in: rect, withAttributes: [
            .foregroundColor: NSColor.placeholderTextColor, .font: font ?? .systemFont(ofSize: 14),
            .paragraphStyle: defaultParagraphStyle ?? .default,
        ])
    }

    /// Explicitly clearing or replacing the editor ends any active input method composition.
    func replaceInput(_ text: String) {
        if hasMarkedText() {
            unmarkText()
            inputContext?.discardMarkedText()
        }
        string = text
    }

    func updateFont(_ newFont: NSFont) {
        font = newFont
        updateParagraphStyle()
    }

    func updateTextAndParagraphStyle(_ text: String) {
        replaceInput(text)
        updateParagraphStyle()
        updateTextBlock?(text)
    }

    // MARK: Private

    @objc
    private func refreshPlaceholderVisibility(_ notification: Notification) {
        guard !placeholder.isEmpty, let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        if storage.length == 0 || storage.length == storage.changeInLength {
            needsDisplay = true
        }
    }

    private func updateColors() {
        backgroundColor = queryColors.input
        textColor = queryColors.text
    }

    private func updateParagraphStyle() {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineHeightMultiple = 1
        style.lineBreakMode = .byWordWrapping
        style.paragraphSpacing = customParagraphSpacing
        defaultParagraphStyle = style
        if let storage = textStorage, storage.length > 0 {
            storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: storage.length))
        }
        needsDisplay = true
    }
}
