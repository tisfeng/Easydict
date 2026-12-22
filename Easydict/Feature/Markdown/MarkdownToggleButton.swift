//
//  MarkdownToggleButton.swift
//  Easydict
//
//  Created by Lin on 2026/4/30.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

/// Switches between rendered Markdown and its source.
final class MarkdownToggleButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    // MARK: Internal

    /// Callback invoked when the user clicks the button. Set from the host
    /// view to refresh the result with the toggled state.
    var clickAction: (() -> ())?

    /// Whether Markdown rendering is currently active for the owning result.
    /// Drives the icon color and the accessibility / tooltip strings.
    var markdownEnabled: Bool = true {
        didSet {
            guard oldValue != markdownEnabled else { return }
            applyVisualState()
        }
    }

    override func updateAppearance() {
        super.updateAppearance()
        applyVisualState()
    }

    // MARK: Private

    private func configure() {
        cornerRadius = 5
        image = NSImage(systemSymbol: .docRichtext)

        clickBlock = { [weak self] _ in
            self?.clickAction?()
        }

        applyVisualState()
    }

    private func applyVisualState() {
        let onColor: NSColor = queryColors.tint
        let offColor = onColor.withAlphaComponent(0.35)

        contentTintColor = markdownEnabled ? onColor : offColor

        toolTip = markdownEnabled
            ? I18nHelper.localizedString("markdown.toggle.tooltip.on")
            : I18nHelper.localizedString("markdown.toggle.tooltip.off")
    }
}
