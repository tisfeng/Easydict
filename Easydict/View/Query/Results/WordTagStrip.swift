//
//  WordTagStrip.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Dictionary labels scroll horizontally when their combined width exceeds the result row.
final class WordTagStrip: NSScrollView {
    // MARK: Lifecycle

    init(_ tags: [String], scale: CGFloat) {
        super.init(frame: .zero)
        drawsBackground = false
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .none
        let content = NSView()
        var x: CGFloat = 0
        var height: CGFloat = 0
        for tag in tags {
            let button = NSButton(frame: .zero)
            button.wantsLayer = true
            button.layer?.borderWidth = 1.2
            button.layer?.cornerRadius = 3
            button.isBordered = false
            button.title = tag
            button.font = .systemFont(ofSize: 12 * scale)
            content.addSubview(button)
            updateColor(of: button)
            button.sizeToFit()
            let size = button.frame.size
            button.frame = NSRect(x: x, y: 0, width: size.width + 6, height: size.height + 3)
            x = button.frame.maxX + 6
            height = max(height, button.frame.height)
        }
        content.frame = NSRect(x: 0, y: 0, width: x, height: height)
        documentView = content
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override var intrinsicContentSize: NSSize { documentView?.frame.size ?? .zero }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        for case let button as NSButton in documentView?.subviews ?? [] { updateColor(of: button) }
    }

    // MARK: Private

    private func updateColor(of button: NSButton) {
        let color = NSColor.color(withHexString: queryColors.isDark ? "#CCCCC8" : "#7A7A78")
        button.layer?.borderColor = color.cgColor
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .foregroundColor: color, .font: button.font ?? NSFont.systemFont(ofSize: 12),
        ])
    }
}
