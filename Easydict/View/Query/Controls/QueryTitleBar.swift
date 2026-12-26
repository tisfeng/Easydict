//
//  QueryTitleBar.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Combine
import SFSafeSymbols

// MARK: - TitlebarQuickAction

/// Keeps the query window's shortcuts and quick actions scoped to the owning panel.
enum TitlebarQuickAction: Int {
    case removeCommentBlockSymbols
    case wordsSegmentation
    case replaceNewlineWithSpace
    case addFavorite
}

// MARK: - QueryTitleBar

final class QueryTitleBar: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configurePin()
        quickAction.style = .link
        quickAction.clickBlock = { [weak self] _ in self?.showQuickActions() }
        screenshotOCR.style = .link
        screenshotOCR.clickBlock = { _ in QueryWindowManager.shared.capture(.preview) }
        for name in [Notification.Name.linkButtonUpdated, .languagePreferenceChanged] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshButtons() }
                .store(in: &subscriptions)
        }
        refreshButtons()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    let pinButton = QueryButton(frame: .zero)
    var menuActionBlock: ((TitlebarQuickAction) -> ())?

    var pin = false {
        didSet { refreshPin() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let AppKit handle the window buttons and dragging behind our shortcuts.
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func layout() {
        super.layout()
        let y = bounds.height - 28
        pinButton.frame = NSRect(x: 10, y: y, width: 24, height: 24)
        for (index, button) in shortcuts.enumerated() {
            button.frame = NSRect(x: bounds.width - 34 - CGFloat(index * 28), y: y, width: 24, height: 24)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshIcons()
    }

    func updateShortcutButtonsToolTip() {
        let config = AppConfiguration.shared
        google.toolTip = tooltip(
            NSLocalizedString("query.open_in_google", comment: ""),
            shortcut: config.googleShortcutString
        )
        dictionary.toolTip = tooltip(
            NSLocalizedString("query.open_in_apple_dictionary", comment: ""),
            shortcut: config.appleDictShortcutString
        )
        eudic.toolTip = tooltip(
            NSLocalizedString("query.open_in_eudic", comment: ""),
            shortcut: config.eudicDictShortcutString
        )
        screenshotOCR.toolTip = tooltip(
            NSLocalizedString("menubar.screenshot_ocr", comment: ""),
            shortcut: config.screenshotOCRShortcutString
        )
        quickAction.toolTip = NSLocalizedString("query.quick_action", comment: "")
        refreshPin()
    }

    // MARK: Private

    private let quickAction = QueryButton(frame: .zero)
    private let screenshotOCR = QueryButton(frame: .zero)
    private let google = OpenLinkButton(frame: .zero)
    private let dictionary = OpenLinkButton(frame: .zero)
    private let eudic = OpenLinkButton(frame: .zero)
    private var shortcuts = [QueryButton]()
    private var pressedPin = false
    private var subscriptions = Set<AnyCancellable>()

    private var iconTint: NSColor {
        .color(withHexString: queryColors.isDark ? "#C0C1C4" : "#797A7F")
    }

    private func configurePin() {
        addSubview(pinButton)
        pinButton.style = .link
        pinButton.onPress = { [weak self] in
            self?.pressedPin = true
            self?.togglePin()
        }
        pinButton.onCancelPress = { [weak self] in
            self?.pressedPin = false
            self?.togglePin()
        }
        pinButton.clickBlock = { [weak self] _ in
            guard let self else { return }
            if !pressedPin { togglePin() }
            pressedPin = false
        }
    }

    private func togglePin() {
        guard let panel = window as? QueryWindow else { return }
        panel.isPinned.toggle()
    }

    private func refreshPin() {
        let name = pin ? "new_pin_selected" : "new_pin_normal"
        let image = NSImage(named: name)?.queryImage(size: NSSize(width: 18, height: 18))
        pinButton.image = pin ? image : image?.imageWithTintColor(iconTint)
        pinButton.toolTip = tooltip(
            pin ? NSLocalizedString("query.unpin", comment: "") : NSLocalizedString("query.pin", comment: ""),
            shortcut: AppConfiguration.shared.pinShortcutString
        )
    }

    private func refreshButtons() {
        let config = AppConfiguration.shared
        shortcuts.forEach { $0.removeFromSuperview() }
        shortcuts.removeAll(keepingCapacity: true)
        if config.showQuickActionButton { shortcuts.append(quickAction) }
        if config.showGoogleQuickLink { shortcuts.append(google) }
        if config.showAppleDictionaryQuickLink { shortcuts.append(dictionary) }
        if config.showEudicQuickLink { shortcuts.append(eudic) }
        if config.showScreenshotOCRQuickLink { shortcuts.append(screenshotOCR) }
        shortcuts.forEach { addSubview($0) }
        google.link = OpenLinkButton.google
        dictionary.link = OpenLinkButton.dictionary
        eudic.link = OpenLinkButton.eudic
        refreshIcons()
        updateShortcutButtonsToolTip()
        needsLayout = true
    }

    private func refreshIcons() {
        let size = NSSize(width: 20, height: 20)
        google.image = NSImage(named: "google_icon")?.queryImage(size: size)
        dictionary.image = NSImage(named: ServiceType.appleDictionary.rawValue)?.queryImage(size: size)
        eudic.image = NSImage(named: "Eudic")?.queryImage(size: size)
        screenshotOCR.image = NSImage.querySymbol(.cameraMeteringMultispot)?
            .imageWithTintColor(iconTint).queryImage(size: size)
        quickAction.image = NSImage.querySymbol(.switch2)?.imageWithTintColor(iconTint).queryImage(size: size)
        refreshPin()
    }

    private func tooltip(_ hint: String, shortcut: String) -> String {
        shortcut.isEmpty ? hint : "\(hint), \(shortcut)"
    }

    private func showQuickActions() {
        let menu = NSMenu()
        let actions: [(String, TitlebarQuickAction)] = [
            (NSLocalizedString("query.add_to_favorites", comment: ""), .addFavorite),
            (NSLocalizedString("query.replace_newline_with_space", comment: ""), .replaceNewlineWithSpace),
            (NSLocalizedString("query.remove_code_comment_symbols", comment: ""), .removeCommentBlockSymbols),
            (NSLocalizedString("query.split_words", comment: ""), .wordsSegmentation),
        ]
        for (title, action) in actions {
            if action == .addFavorite, !AppConfiguration.shared.enableQueryRecords { continue }
            let item = menu.addItem(
                withTitle: title,
                action: #selector(selectAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = Int(action.rawValue)
        }
        menu.addItem(.separator())
        let settings = menu.addItem(
            withTitle: NSLocalizedString("common.open_app_settings", comment: ""),
            action: #selector(openSettings), keyEquivalent: ""
        )
        settings.target = self
        menu.popUp(belowView: quickAction)
    }

    @objc
    private func selectAction(_ sender: NSMenuItem) {
        if let action = TitlebarQuickAction(rawValue: sender.tag) { menuActionBlock?(action) }
    }

    @objc
    private func openSettings() {
        // Floating query panels do not activate the app, so Settings can open behind other windows.
        NSApplication.shared.activateApp()
        NotificationCenter.default.post(name: .openSettings, object: nil)
    }
}
