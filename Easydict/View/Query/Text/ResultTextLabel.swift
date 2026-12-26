//
//  ResultTextLabel.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - ResultTextLabel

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
        let content = NSMutableAttributedString(string: text ?? "", attributes: [
            .paragraphStyle: style,
            .font: font ?? .systemFont(ofSize: 14),
            .foregroundColor: resolvedForegroundColor,
        ])
        content.applyKernExcludingCursiveScripts(0.2)
        textStorage?.setAttributedString(content)
    }

    func oneLineSize() -> NSSize {
        measuredSize()
    }

    // MARK: Private

    private var configuredFont: NSFont?
}

// MARK: - NSMutableAttributedString

extension NSMutableAttributedString {
    /// Applies letter tracking only to text that can accept it.
    ///
    /// Core Text implements positive tracking on cursive scripts such as Arabic by
    /// inserting tatweel (U+0640) glyphs between joined letters. That stretches the
    /// joins and makes an initial form read like a medial one, so cursive letters and
    /// their marks keep their natural shaping and only the remaining runs receive `kern`.
    ///
    /// - Parameter kern: The tracking to apply, in points.
    func applyKernExcludingCursiveScripts(_ kern: CGFloat) {
        guard length > 0 else { return }
        let text = string
        var runStart: String.Index?
        var index = text.startIndex

        func flush(upTo end: String.Index) {
            guard let start = runStart else { return }
            addAttribute(.kern, value: kern, range: NSRange(start ..< end, in: text))
            runStart = nil
        }

        while index < text.endIndex {
            if text[index].unicodeScalars.contains(where: isCursiveScript) {
                flush(upTo: index)
            } else if runStart == nil {
                runStart = index
            }
            index = text.index(after: index)
        }
        flush(upTo: text.endIndex)
    }
}

/// Unicode blocks whose letters join contextually, where tracking inserts tatweel.
private let cursiveScriptRanges: [ClosedRange<UInt32>] = [
    0x0600 ... 0x06FF, // Arabic
    0x0700 ... 0x074F, // Syriac
    0x0750 ... 0x077F, // Arabic Supplement
    0x0780 ... 0x07BF, // Thaana
    0x07C0 ... 0x07FF, // NKo
    0x0800 ... 0x083F, // Samaritan
    0x0840 ... 0x085F, // Mandaic
    0x0860 ... 0x086F, // Syriac Supplement
    0x0870 ... 0x089F, // Arabic Extended-B
    0x08A0 ... 0x08FF, // Arabic Extended-A
    0xFB50 ... 0xFDFF, // Arabic Presentation Forms-A
    0xFE70 ... 0xFEFF, // Arabic Presentation Forms-B
    0x10EC0 ... 0x10EFF, // Arabic Extended-C
]

/// Only letters and their marks need the cursive exemption. Digits and
/// punctuation inside the same blocks can still take tracking.
private func isCursiveScript(_ scalar: Unicode.Scalar) -> Bool {
    guard cursiveScriptRanges.contains(where: { $0.contains(scalar.value) }) else { return false }
    switch scalar.properties.generalCategory {
    case .enclosingMark, .lowercaseLetter, .modifierLetter, .nonspacingMark, .otherLetter,
         .spacingMark, .titlecaseLetter, .uppercaseLetter:
        return true
    default:
        return false
    }
}
