//
//  ResultTextLabel.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Selectable result text. Keep the base font separately from the current selection's rich text.
class ResultTextLabel: QueryMenuTextView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        isEditable = false
        backgroundColor = .clear
        autoresizingMask = [.height, .width]
        self.font = .systemFont(ofSize: 14)
        self.textContainer?.lineFragmentPadding = 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override var font: NSFont? {
        get { configuredFont ?? super.font }
        set {
            guard configuredFont != newValue else { return }
            configuredFont = newValue
            super.font = newValue
            updateDisplayedText()
        }
    }

    var text: String? {
        didSet { if oldValue != text { updateDisplayedText() } }
    }

    var textForegroundColor: NSColor? {
        didSet { if oldValue != textForegroundColor { updateDisplayedText() } }
    }

    var lineSpacing: CGFloat = 4 {
        didSet { if oldValue != lineSpacing { updateDisplayedText() } }
    }

    var paragraphSpacing: CGFloat = 0 {
        didSet { if oldValue != paragraphSpacing { updateDisplayedText() } }
    }

    var resolvedForegroundColor: NSColor {
        textForegroundColor ?? queryColors.text
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDisplayedText()
    }

    func updateDisplayedText() {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.paragraphSpacing = paragraphSpacing
        let content = NSAttributedString(string: text ?? "", attributes: [
            .paragraphStyle: style,
            .kern: 0.2,
            .font: font ?? .systemFont(ofSize: 14),
            .foregroundColor: resolvedForegroundColor,
        ])
        textStorage?.setAttributedString(content)
    }

    func oneLineSize() -> NSSize {
        measuredSize()
    }

    // MARK: Private

    private var configuredFont: NSFont?
}
