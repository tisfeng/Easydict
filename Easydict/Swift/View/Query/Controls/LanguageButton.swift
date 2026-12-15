//
//  LanguageButton.swift
//  Easydict
//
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

    var selected: Language = .auto
    var onSelect: ((Language) -> ())?
    var isTarget = false
    var includesAutomatic = true

    func label(for language: Language) -> String {
        if isTarget, language == .auto, I18nHelper.shared.isSimplifiedChineseLocalize {
            return "自动选择"
        }
        return language.localizedName
    }

    // MARK: Private

    private func showLanguages() {
        let menu = NSMenu()
        for language in Language.allCases where includesAutomatic || language != .auto {
            let item = menu.addItem(
                withTitle: "\(language.flagEmoji) \(label(for: language))",
                action: #selector(choose(_:)), keyEquivalent: ""
            )
            item.representedObject = language.rawValue
            item.target = self
            item.state = selected == language ? .on : .off
        }
        menu.popUp(belowView: self)
    }

    @objc
    private func choose(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        selected = Language(rawValue: id)
        onSelect?(selected)
    }
}

// MARK: - DetectedLanguageButton

@objc(EZDetectLanguageButton)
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
            self?.menuItemSeletedBlock?(language)
        }
    }

    // MARK: Internal

    override var intrinsicContentSize: NSSize {
        NSSize(width: attributedTitle.width + 8, height: 20)
    }

    @objc var menuItemSeletedBlock: ((Language) -> ())?
    @objc var showAutoLanguage = false

    @objc var detectedLanguage: Language = .auto {
        didSet {
            selected = detectedLanguage
            setFaded(detectedLanguage == .auto && !showAutoLanguage)
            let label = NSMutableAttributedString(
                string: NSLocalizedString("detected", comment: "") + " ",
                attributes: [.foregroundColor: NSColor.gray, .font: NSFont.systemFont(ofSize: 10)]
            )
            label.append(NSAttributedString(
                string: detectedLanguage.localizedName,
                attributes: [.foregroundColor: NSColor.ez_blueTitle(), .font: NSFont.systemFont(ofSize: 10)]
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
