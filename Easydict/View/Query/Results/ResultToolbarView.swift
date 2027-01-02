//
//  ResultToolbarView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

/// Stable controls for an expanded card. The owning row validates asynchronous actions.
final class ResultToolbarView: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for button in buttons { addSubview(button) }
        audio.playAudioBlock = { [weak self] in self?.row?.playTranslation() }
        copyButton.clickBlock = { [weak self] _ in self?.row?.result.copiedText?.copyAndShowToast(true) }
        replace.clickBlock = { [weak self] _ in
            guard let self, let row, let text = row.result.copiedText, !text.isEmpty else { return }
            replace.replaceSelectedText(text)
            row.onReplace?()
        }
        anki.toolTip = NSLocalizedString("anki.connect.add_button", comment: "")
        anki.clickBlock = { [weak self] button in
            button.isEnabled = false
            self?.row?.addToAnki()
        }
        pairs.clickBlock = { [weak self] _ in self?.row?.toggleSentencePairs() }
        markdown.clickAction = { [weak self] in self?.onToggleMarkdown?() }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    static let height: CGFloat = 30

    var onToggleMarkdown: (() -> ())?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 6
        for button in buttons where !button.isHidden {
            // Match the optical baseline of the document symbol with the other icons.
            let y = bounds.midY - 12 + (button === markdown ? 0.5 : 0)
            button.frame = NSRect(x: x, y: y, width: 24, height: 24)
            x += 25
        }
    }

    func display(_ presentation: ResultPresentation, for row: ResultRowState) {
        self.row = row
        audio.audioPlayer = row.player
        audio.isEnabled = presentation.canPlay
        copyButton.isEnabled = presentation.canCopy
        let apple = row.service.serviceType() == .appleDictionary
        link.toolTip = apple
            ? NSLocalizedString("query.open_in_apple_dictionary", comment: "")
            : NSLocalizedString("common.open_web_link", comment: "")
        link.link = row.service.wordLink(row.result.queryModel)
        if row.usesDictionary, row.result.htmlString?.isEmpty != false { link.isEnabled = false }
        replace.isHidden = !row.showReplacement
        replace.isEnabled = presentation.canPlay
        anki.isHidden = !presentation.hasAnki
        anki.isEnabled = !row.addedToAnki
        pairs.isHidden = !presentation.hasSentencePairs
        if presentation.hasSentencePairs {
            let active = presentation.showsSentencePairs
            pairs.image = NSImage.querySymbol(active ? .characterBubbleFill : .characterBubble)
            pairs.image?.isTemplate = true
            pairs.toolTip = active
                ? NSLocalizedString("query.translation_only", comment: "")
                : NSLocalizedString("query.sentence_pairs", comment: "")
            pairs.setAccessibilityLabel(pairs.toolTip)
        }
        markdown.isHidden = !presentation.hasMarkdownToggle
        markdown.markdownEnabled = row.markdown
        markdown.isEnabled = presentation.canPlay
        needsLayout = true
    }

    // MARK: Private

    private weak var row: ResultRowState?
    private let audio = AudioButton(frame: .zero)
    private let copyButton = CopyButton(frame: .zero)
    private let link = OpenLinkButton(frame: .zero)
    private let replace = ReplaceTextButton(frame: .zero)
    private let anki = QueryButton.symbol(AnkiConnectClient.addNoteButtonSymbolName)
    private let pairs = QueryButton(frame: .zero)
    private let markdown = MarkdownToggleButton(frame: .zero)

    private var buttons: [NSButton] { [audio, copyButton, link, replace, anki, pairs, markdown] }

    private func updateColors() {
        link.image = NSImage.querySymbol(.link)?
            .imageWithTintColor(queryColors.tint)
    }
}
