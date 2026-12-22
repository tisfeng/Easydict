//
//  LanguageBarView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - LanguageBarView

/// Source, target and swap stay centered as the selected languages and window width change.
final class LanguageBarView: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        target.isTarget = true
        addSubview(source)
        addSubview(target)
        addSubview(swap)
        swap.image = NSImage(named: "transform")
        swap.clickBlock = { [weak self] _ in self?.toggleTranslationLanguagesBlock?() }
        source.onSelect = { [weak self] language in
            guard let self, let model = queryModel, language != model.userSourceLanguage else { return }
            model.userSourceLanguage = language
            MyConfiguration.shared.fromLanguage = language
            update()
            enterActionBlock?(language, model.userTargetLanguage)
        }
        target.onSelect = { [weak self] language in
            guard let self, let model = queryModel, language != model.userTargetLanguage else { return }
            model.userTargetLanguage = language
            MyConfiguration.shared.toLanguage = language
            update()
            enterActionBlock?(model.userSourceLanguage, language)
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    var enterActionBlock: ((TranslationLanguage, TranslationLanguage) -> ())?
    var toggleTranslationLanguagesBlock: (() -> ())?

    var queryModel: QueryModel? { didSet { update() } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        let height: CGFloat = 26
        let y = (bounds.height - height) / 2
        let half = max(0, (bounds.width - height) / 2)
        swap.frame = NSRect(x: half, y: y, width: height, height: height)
        for button in [source, target] {
            let width = min(half, button.intrinsicContentSize.width)
            let origin = button === source ? 0 : swap.frame.maxX
            button.frame = NSRect(x: round(origin + (half - width) / 2), y: y, width: width, height: height)
        }
    }

    // MARK: Private

    private let source = LanguageSelector(frame: .zero)
    private let swap = QueryButton(frame: .zero)
    private let target = LanguageSelector(frame: .zero)

    private func updateColors() {
        layer?.backgroundColor = queryColors.header.cgColor
        swap.contentTintColor = queryColors.tint
    }

    private func update() {
        guard let model = queryModel else { return }
        swap.toolTip = NSLocalizedString("toggle_languages", comment: "") + ", ⌘+T"
        source.display(model.userSourceLanguage, automatic: model.queryFromLanguage)
        target.display(model.userTargetLanguage, automatic: model.queryTargetLanguage)
        needsLayout = true
    }
}

// MARK: - LanguageSelector

private final class LanguageSelector: LanguageButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(arrow)
        addSubview(name)
        name.isEditable = false
        name.isBordered = false
        name.backgroundColor = .clear
        name.font = .systemFont(ofSize: 13)
        name.maximumNumberOfLines = 1
        name.lineBreakMode = .byTruncatingTail
        updateAppearance()
    }

    // MARK: Internal

    override var intrinsicContentSize: NSSize {
        NSSize(width: 22 + name.intrinsicContentSize.width, height: 26)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Keep clicks on the label and arrow routed to the button inside the table row.
        super.hitTest(point) == nil ? nil : self
    }

    override func layout() {
        super.layout()
        arrow.frame = NSRect(x: 8, y: 10, width: 8, height: 8)
        let height = name.intrinsicContentSize.height
        name.frame = NSRect(
            x: 19,
            y: (bounds.height - height) / 2,
            width: max(0, bounds.width - 22),
            height: height
        )
    }

    override func updateAppearance() {
        super.updateAppearance()
        name.textColor = queryColors.text
        arrow.image = NSImage(named: "arrow_down_filling")?
            .imageWithTintColor(queryColors.tint)
    }

    func display(_ language: TranslationLanguage, automatic: TranslationLanguage) {
        selected = language
        let actual = language == .auto ? automatic : language
        name.stringValue = "\(label(for: language)) \(actual.flagEmoji)"
        toolTip = language == .auto && actual != .auto ? actual.localizedName : nil
        setAccessibilityLabel(name.stringValue)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    // MARK: Private

    private let name = NSTextField(frame: .zero)
    private let arrow = NSImageView()
}
