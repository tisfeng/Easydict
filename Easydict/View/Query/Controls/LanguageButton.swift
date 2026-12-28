//
//  LanguageButton.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - LanguageButton

/// Builds the list on demand so the current locale, preferences and selection are always reflected.
class LanguageButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clickBlock = { [weak self] _ in self?.showLanguages() }
    }

    // MARK: Internal

    var selected: TranslationLanguage = .auto
    var onSelect: ((TranslationLanguage) -> ())?
    var isTarget = false
    var includesAutomatic = true

    func label(for language: TranslationLanguage) -> String {
        if isTarget, language == .auto {
            return I18nHelper.localizedString("language.auto_select")
        }
        return language.localizedName
    }

    // MARK: Private

    private func showLanguages() {
        let menu = NSMenu()
        var languages = LanguagePreferences.common
        if selected != .auto, !languages.contains(selected) {
            languages.append(selected)
        }
        if includesAutomatic {
            addLanguages([.auto], to: menu)
            menu.addItem(.separator())
        }
        addLanguages(languages, to: menu)

        let remaining = LanguagePreferences.remainingLanguages(excluding: languages, locale: AppLanguage.current.locale)
        if !remaining.isEmpty {
            if !languages.isEmpty { menu.addItem(.separator()) }
            let more = menu.addItem(
                withTitle: I18nHelper.localizedString("language.more"), action: nil, keyEquivalent: ""
            )
            let submenu = NSMenu()
            addLanguages(remaining, to: submenu)
            more.submenu = submenu
        }
        menu.popUp(belowView: self)
    }

    private func addLanguages(_ languages: [TranslationLanguage], to menu: NSMenu) {
        for language in languages {
            let item = menu.addItem(
                withTitle: "\(language.flagEmoji) \(label(for: language))",
                action: #selector(choose(_:)), keyEquivalent: ""
            )
            item.representedObject = language
            item.target = self
            item.state = selected == language ? .on : .off
        }
    }

    @objc
    private func choose(_ item: NSMenuItem) {
        guard let language = item.representedObject as? TranslationLanguage else { return }
        selected = language
        onSelect?(selected)
    }
}

// MARK: - DetectedLanguageButton

final class DetectedLanguageButton: LanguageButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        includesAutomatic = false
        style = .language
        cornerRadius = 10
        alphaValue = 0
        onSelect = { [weak self] language in
            self?.detectedLanguage = language
            self?.onLanguageChange?(language)
        }
    }

    // MARK: Internal

    override var intrinsicContentSize: NSSize {
        // Preserve the old text container's 5 pt inset and the button's 4 pt margin on each side.
        NSSize(width: attributedTitle.size().width + 18, height: 20)
    }

    var onLanguageChange: ((TranslationLanguage) -> ())?
    var showAutoLanguage = false

    var detectedLanguage: TranslationLanguage = .auto {
        didSet {
            selected = detectedLanguage
            setFaded(detectedLanguage == .auto && !showAutoLanguage)
            let label = NSMutableAttributedString(
                string: NSLocalizedString("language.detected", comment: "") + " ",
                attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 11)]
            )
            label.append(NSAttributedString(
                string: detectedLanguage.localizedName,
                attributes: [.foregroundColor: QueryColors.link, .font: NSFont.systemFont(ofSize: 11)]
            ))
            attributedTitle = label
            invalidateIntrinsicContentSize()
        }
    }
}

extension NSView {
    func setFaded(_ hidden: Bool) {
        let alpha: CGFloat = hidden ? 0 : 1
        if !hidden { isHidden = false }
        guard alphaValue != alpha else { isHidden = hidden; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            animator().alphaValue = alpha
        } completionHandler: { [weak self] in
            guard let self, alphaValue == alpha else { return }
            isHidden = hidden
        }
    }
}
