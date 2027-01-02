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
        pluginActionSpinner.style = .spinning
        pluginActionSpinner.controlSize = .mini
        pluginActionSpinner.isDisplayedWhenStopped = false
        addSubview(pluginActionSpinner)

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
        markdown.clickAction = { [weak self] in self?.onToggleMarkdown?() }
        pluginActionsButton.toolTip = NSLocalizedString("plugin.actions.menu.tooltip", comment: "")
        pluginActionsButton.isHidden = true
        pluginActionsButton.clickBlock = { [weak self] button in
            self?.showPluginActionsMenu(from: button)
        }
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
        if !pluginActionsButton.isHidden {
            let spinnerSize: CGFloat = 14
            pluginActionSpinner.frame = NSRect(
                x: pluginActionsButton.frame.midX - spinnerSize / 2,
                y: pluginActionsButton.frame.midY - spinnerSize / 2,
                width: spinnerSize,
                height: spinnerSize
            )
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
        markdown.isHidden = !presentation.hasMarkdownToggle
        markdown.markdownEnabled = row.markdown
        markdown.isEnabled = presentation.canPlay

        let matchedActions = row.availablePluginActions()
        currentPluginActions = matchedActions
        let hasPluginActions = !matchedActions.isEmpty
        pluginActionsButton.isHidden = !hasPluginActions
        pluginActionsButton.isEnabled = hasPluginActions && !row.isRunningPluginAction
        if hasPluginActions, row.isRunningPluginAction {
            pluginActionsButton.alphaValue = 0.01
            pluginActionSpinner.startAnimation(nil)
        } else {
            pluginActionsButton.alphaValue = 1
            pluginActionSpinner.stopAnimation(nil)
        }

        needsLayout = true
    }

    // MARK: Private

    private weak var row: ResultRowState?
    private var currentPluginActions: [PluginMatchedAction] = []
    private let audio = AudioButton(frame: .zero)
    private let copyButton = CopyButton(frame: .zero)
    private let link = OpenLinkButton(frame: .zero)
    private let replace = ReplaceTextButton(frame: .zero)
    private let anki = QueryButton.symbol(AnkiConnectClient.addNoteButtonSymbolName)
    private let markdown = MarkdownToggleButton(frame: .zero)
    private let pluginActionsButton = QueryButton.symbol(SFSymbol.ellipsisCircle.rawValue)
    private let pluginActionSpinner = NSProgressIndicator(frame: .zero)

    private var buttons: [NSButton] { [audio, copyButton, link, replace, anki, markdown, pluginActionsButton] }

    private func showPluginActionsMenu(from button: NSButton) {
        guard let row else { return }
        let actions = row.availablePluginActions()
        currentPluginActions = actions
        guard !actions.isEmpty else { return }

        let menu = NSMenu()
        let distinctPluginCount = Set(actions.map(\.pluginID)).count
        var lastPluginID: String?

        for (index, matched) in actions.enumerated() {
            if distinctPluginCount > 1, matched.pluginID != lastPluginID {
                if lastPluginID != nil {
                    menu.addItem(.separator())
                }
                menu.addItem(.sectionHeader(title: matched.pluginName))
                lastPluginID = matched.pluginID
            }

            let item = NSMenuItem(
                title: matched.action.title,
                action: #selector(handlePluginActionMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = index
            if let description = matched.action.description, !description.isEmpty {
                item.toolTip = description
            }
            if let iconName = matched.action.icon, !iconName.isEmpty {
                let symbol = SFSymbol(rawValue: iconName)
                if SFSymbol.allSymbols.contains(symbol) {
                    let symbolImage = NSImage(systemSymbol: symbol)
                    symbolImage.isTemplate = true
                    item.image = symbolImage
                }
            }
            menu.addItem(item)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 2), in: button)
    }

    @objc
    private func handlePluginActionMenuItem(_ sender: NSMenuItem) {
        let index = sender.tag
        guard currentPluginActions.indices.contains(index) else { return }
        row?.executePluginAction(currentPluginActions[index])
    }

    private func updateColors() {
        link.image = NSImage.querySymbol(.link)?
            .imageWithTintColor(queryColors.tint)
    }
}
