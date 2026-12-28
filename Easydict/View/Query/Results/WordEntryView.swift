//
//  WordEntryView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Dictionary rows are built once per entry. Resizing only lays out their native AppKit controls.
final class WordEntryView: NSView {
    // MARK: Lifecycle

    init(entry: WordEntry, scale: CGFloat, delegate: NSTextViewDelegate) {
        self.delegate = delegate
        self.entry = entry
        self.scale = scale
        super.init(frame: .zero)
        autoresizesSubviews = false
        var previous: WordEntry.Line?
        for line in entry.lines {
            switch line {
            case let .pronunciation(item):
                addPronunciation(item, first: previous == nil)
            case let .tags(tags):
                addTags(tags)
            case let .meaning(part, text):
                let spacing: CGFloat = if case .meaning = previous { 6 } else { 12 }
                addDefinition(part, text: text, gap: 2, spacing: spacing)
            case let .inflections(name, words):
                let spacing: CGFloat = if case .inflections = previous { 6 } else { 12 }
                addWords(name + ":", words, spacing: spacing, wrap: false)
            case let .heading(title):
                addHeading(title, spacing: 12)
            case let .related(part, words):
                addWords(part, words, spacing: 2, wrap: true)
            case let .phrase(part, word, meaning):
                let spacing: CGFloat = if case .phrase = previous { 2 } else { 8 }
                if let part { addHeading(part, spacing: 6) }
                addPhrase(word, meaning: meaning, spacing: part == nil ? spacing : 2)
            case let .sectionHeading(title):
                if previous != nil { addSeparator() }
                addRichText(title, font: .systemFont(ofSize: 15 * scale, weight: .semibold), spacing: 10)
            case let .richText(text):
                let spacing: CGFloat = if case .sectionHeading = previous { 8 } else { 10 }
                addRichText(text, font: .systemFont(ofSize: 14 * scale), spacing: spacing)
            case let .etymology(text):
                addDefinition(
                    NSLocalizedString("query.dictionary.etymology", comment: ""),
                    text: text,
                    gap: 0,
                    spacing: 12
                )
            }
            previous = line
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override var isFlipped: Bool { true }

    let entry: WordEntry
    let scale: CGFloat
    var onSelect: ((String) -> ())?
    var onPronounce: ((WordPhonetic, PronunciationPlayer) -> ())?

    func arrange(width: CGFloat, afterText: Bool) -> CGFloat {
        guard width > 0 else { return 0 }
        var y: CGFloat = 0
        for row in rows {
            y += row.spacing
            if !afterText, row.isFirstPronunciation { y = 8 }
            y += row.layout(width, y)
        }
        return y
    }

    // MARK: Private

    private struct Row {
        let spacing: CGFloat
        var isFirstPronunciation = false
        let layout: (_ width: CGFloat, _ top: CGFloat) -> CGFloat
    }

    private weak var delegate: NSTextViewDelegate?
    private var rows: [Row] = []

    private func label(_ text: String, caption: Bool = false, padding: CGFloat = 2) -> TranslationResultLabel {
        let view = TranslationResultLabel(frame: .zero)
        view.markdownEnabled = false
        view.textContainer?.lineFragmentPadding = padding
        view.font = caption ? .systemFont(ofSize: 13 * scale, weight: .medium) : .systemFont(ofSize: 14 * scale)
        if caption { view.textForegroundColor = .secondaryLabelColor }
        view.text = text
        addSubview(view)
        return view
    }

    private func link(_ word: String) -> WordButton {
        let button = WordButton(frame: .zero)
        button.fontSize = 14 * scale
        button.title = word
        button.clickBlock = { [weak self] _ in self?.onSelect?(word) }
        addSubview(button)
        return button
    }

    private func addPronunciation(_ phonetic: WordPhonetic, first: Bool) {
        let title = label(phonetic.name ?? "", caption: true)
        let value = phonetic.value?.trim() ?? ""
        let sound = value.isEmpty ? nil : label("/ \(value) /", padding: 0)
        sound?.font = .systemFont(ofSize: 13 * scale)
        let button = AudioButton(frame: .zero)
        let player = PronunciationPlayer()
        button.audioPlayer = player
        button.playAudioBlock = { [weak self] in self?.onPronounce?(phonetic, player) }
        addSubview(button)
        let size = title.oneLineSize()
        let soundSize = sound?.oneLineSize() ?? .zero
        rows.append(Row(spacing: first ? 12 : 6, isFirstPronunciation: first) { _, y in
            let height = max(size.height, soundSize.height)
            let center = y + height / 2
            title.frame = NSRect(origin: NSPoint(x: 8, y: center - size.height / 2), size: size)
            sound?.frame = NSRect(
                origin: NSPoint(x: title.frame.maxX + 8, y: center - soundSize.height / 2), size: soundSize
            )
            let x = (sound ?? title).frame.maxX + 5
            button.frame = NSRect(x: x, y: center - 11.5, width: 23, height: 23)
            return height
        })
    }

    private func addTags(_ tags: [String]) {
        let strip = WordTagStrip(tags, scale: scale)
        addSubview(strip)
        rows.append(Row(spacing: 15) { width, y in
            let size = strip.intrinsicContentSize
            strip.frame = NSRect(x: 10, y: y, width: min(size.width, max(0, width - 16)), height: size.height)
            return size.height
        })
    }

    private func addHeading(_ name: String, spacing: CGFloat) {
        let title = label(name, caption: true)
        let size = title.oneLineSize()
        rows.append(Row(spacing: spacing) { _, y in
            title.frame = NSRect(origin: NSPoint(x: 8, y: y), size: size)
            return size.height
        })
    }

    private func addSeparator() {
        let separator = NSBox()
        separator.boxType = .separator
        addSubview(separator)
        rows.append(Row(spacing: 14) { width, y in
            separator.frame = NSRect(x: 10, y: y, width: max(0, width - 20), height: 1)
            return 1
        })
    }

    private func addRichText(_ text: NSAttributedString, font: NSFont, spacing: CGFloat) {
        let content = DictionaryRichTextLabel(frame: .zero)
        content.font = font
        content.styledText = text
        content.delegate = delegate
        addSubview(content)
        rows.append(Row(spacing: spacing) { width, y in
            let available = max(1, width - 16)
            let height = content.measuredHeight(width: available)
            content.frame = NSRect(x: 8, y: y, width: available, height: height)
            return height
        })
    }

    private func addDefinition(_ part: String, text: String, gap: CGFloat, spacing: CGFloat) {
        let title = part.isEmpty ? nil : label(part, caption: true)
        let size = title?.oneLineSize() ?? .zero
        let content = label(text)
        content.delegate = delegate
        rows.append(Row(spacing: spacing) { width, y in
            title?.frame = NSRect(origin: NSPoint(x: 8, y: y), size: size)
            let x = 8 + size.width + (title == nil ? 0 : gap)
            let available = max(1, width - x - 8)
            let height = max(size.height, content.measuredHeight(width: available))
            content.frame = NSRect(x: x, y: y, width: available, height: height)
            return height
        })
    }

    private func addWords(_ name: String, _ words: [String], spacing: CGFloat, wrap: Bool) {
        let title = label(name, caption: true)
        let size = title.oneLineSize()
        let links = words.map(link)
        rows.append(Row(spacing: spacing) { width, y in
            let firstHeight = wrap ? links.first?.frame.height ?? size.height : size.height
            title.frame = NSRect(origin: NSPoint(x: 8, y: y + (firstHeight - size.height) / 2), size: size)
            let start = title.frame.maxX
            var x = start
            var top = y
            for button in links {
                if wrap, x > start, x + button.frame.width > width {
                    x = start
                    top += firstHeight
                }
                button.setFrameOrigin(NSPoint(x: x, y: top + (firstHeight - button.frame.height) / 2))
                x = button.frame.maxX + (wrap ? 0 : 3)
            }
            return top - y + firstHeight
        })
    }

    private func addPhrase(_ word: String, meaning: String, spacing: CGFloat) {
        let button = link(word)
        // Preserve the original trailing space in the display title, never in the lookup text.
        button.title = word + " "
        button.lineBreakMode = .byWordWrapping
        let content = label(meaning)
        rows.append(Row(spacing: spacing) { width, y in
            let maxWidth = max(1, width / 2)
            let buttonWidth = min(maxWidth, button.intrinsicContentSize.width)
            let textBounds = button.attributedTitle.boundingRect(
                with: NSSize(width: maxWidth, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin
            )
            let buttonHeight = ceil(textBounds.height) + button.expandValue
            button.frame = NSRect(x: 6, y: y, width: buttonWidth, height: buttonHeight)
            let x = button.frame.maxX + 4
            let available = max(1, width - x - 5)
            let offset = button.expandValue / 2
            let height = max(buttonHeight - offset, content.measuredHeight(width: available))
            content.frame = NSRect(x: x, y: y + offset, width: available, height: height)
            return height + offset
        })
    }
}
