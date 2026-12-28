//
//  ResultContentView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Reuses text views between stream updates. Only the dictionary section depends on word metadata.
final class ResultContentView: NSView, NSTextViewDelegate {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizesSubviews = false
        for view in [headword, warning, translation, hint, prompt] { addSubview(view) }
        headword.markdownEnabled = false
        warning.textColor = .secondaryLabelColor
        translation.delegate = self
        hint.isBordered = false
        hint.isEditable = false
        hint.backgroundColor = .clear
        hint.stringValue = NSLocalizedString("query.result.see_also", comment: "")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override var isFlipped: Bool { true }

    func display(_ presentation: ResultPresentation, for row: ResultRowState, width: CGFloat) -> CGFloat {
        switch presentation.body {
        case .dictionary:
            for view in [headword, warning, translation, hint, prompt] { view.isHidden = true }
            entry?.removeFromSuperview()
            entry = nil
            let view = row.dictionaryView(width: width)
            if page !== view {
                detachPage()
                if let view { addSubview(view) }
                page = view
            }
            let height = row.documentHeight
            view?.frame = NSRect(x: 2, y: 0, width: max(1, width - 4), height: height)
            return height
        case let .text(content):
            detachPage()
            translation.showsSentencePairs = presentation.showsSentencePairs
            return display(content, for: row, width: width)
        }
    }

    func detachPage() {
        if page?.superview === self { page?.removeFromSuperview() }
        page = nil
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        QueryWindowManager.shared.closeFloatingWindow()
        return true
    }

    // MARK: Private

    private let headword = TranslationResultLabel(frame: .zero)
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let translation = TranslationResultLabel(frame: .zero)
    private let hint = NSTextField(frame: .zero)
    private let prompt = WordButton(frame: .zero)
    private var entry: WordEntryView?
    private weak var page: NSView?

    private func display(
        _ content: ResultPresentation.TextContent,
        for row: ResultRowState,
        width: CGFloat
    )
        -> CGFloat {
        let scale = AppConfiguration.shared.fontSizeRatio
        let available = max(1, width - 16)
        var y: CGFloat = 0
        headword.isHidden = content.headword == nil
        if let word = content.headword {
            headword.font = .systemFont(ofSize: 24 * scale, weight: .semibold)
            headword.text = word
            headword.frame = NSRect(origin: NSPoint(x: 8, y: 8), size: headword.oneLineSize())
            y = headword.frame.maxY
        }
        warning.isHidden = content.warning == nil
        if let message = content.warning {
            warning.font = .systemFont(ofSize: 13 * scale, weight: .medium)
            warning.stringValue = message
            let bounds = NSRect(x: 0, y: 0, width: available, height: .greatestFiniteMagnitude)
            let height = warning.cell?.cellSize(forBounds: bounds).height ?? 0
            warning.frame = NSRect(x: 8, y: y + 8, width: available, height: height)
            y = warning.frame.maxY
        }
        translation.isHidden = content.translation == nil
        if let text = content.translation {
            translation.font = .systemFont(ofSize: 14 * scale)
            translation.markdownEnabled = content.markdown
            translation.text = text
            let height = translation.measuredHeight(width: available)
            y += (content.headword == nil ? 8 : 14) + content.inset
            translation.frame = NSRect(x: 8, y: y, width: available, height: height)
            y += height
        }
        hint.isHidden = content.prompt == nil
        prompt.isHidden = content.prompt == nil
        if let link = content.prompt {
            hint.font = .systemFont(ofSize: 14 * scale)
            hint.sizeToFit()
            prompt.title = link.title
            prompt.openURL = link.url
            hint.setFrameOrigin(NSPoint(x: 8, y: y + 20))
            prompt.setFrameOrigin(NSPoint(x: hint.frame.maxX, y: hint.frame.midY - prompt.frame.height / 2))
            y += 20 + prompt.frame.height
        }
        if entry?.entry != content.entry || entry?.scale != scale {
            entry?.removeFromSuperview()
            entry = content.entry.map { WordEntryView(entry: $0, scale: scale, delegate: self) }
            if let entry { addSubview(entry) }
        }
        if let entry {
            entry.onSelect = { [weak row] word in row?.onQuery?(word) }
            entry.onPronounce = { [weak row] item, player in row?.pronounce(item, with: player) }
            let height = entry.arrange(width: width, afterText: y > 0)
            entry.frame = NSRect(x: 0, y: y, width: width, height: height)
            y += height
        }
        return y
    }
}
