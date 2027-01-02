//
//  ResultCardView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// A reusable table cell. Header, content and toolbar have independent lifetimes and layout.
final class ResultCardView: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        autoresizesSubviews = false
        for view in [header, content, toolbar] { addSubview(view) }
        toolbar.onToggleMarkdown = { [weak self] in
            guard let self else { return }
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.2
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(fade, forKey: "markdown")
            row?.toggleMarkdown()
        }
        updateBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    static let headerHeight: CGFloat = 28

    override var isFlipped: Bool { true }

    private(set) var row: ResultRowState?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    override func layout() {
        super.layout()
        if serviceBarBelow { header.frame.origin.y = max(0, bounds.height - Self.headerHeight) }
    }

    func display(_ state: ResultRowState, serviceBarBelow: Bool = false) {
        self.serviceBarBelow = serviceBarBelow
        needsLayout = true
        if state !== row { content.detachPage() }
        row = state
        state.synchronize()
        header.display(state)
        updateExpandedState()
    }

    // MARK: Private

    private var serviceBarBelow = false
    private let header = ResultHeaderView(frame: .zero)
    private let content = ResultContentView(frame: .zero)
    private let toolbar = ResultToolbarView(frame: .zero)

    private func updateExpandedState() {
        guard let row else { return }
        let show = row.isExpanded && row.result.hasShowingResult
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        header.updateStatus()
        content.isHidden = !show
        toolbar.isHidden = !show
        guard show else {
            content.detachPage()
            row.height = Self.headerHeight
            return
        }
        let presentation = ResultPresentation(row)
        let width = bounds.width
        let height = content.display(presentation, for: row, width: width)
        content.frame = NSRect(x: 0, y: serviceBarBelow ? 0 : Self.headerHeight, width: width, height: height)
        toolbar.isHidden = row.awaitingDictionary
        toolbar.display(presentation, for: row)
        toolbar.frame = NSRect(x: 0, y: content.frame.maxY, width: width, height: ResultToolbarView.height)
        // Keep the previous height while reloading a discarded document.
        if !row.awaitingDictionary { row.height = toolbar.frame.maxY + (serviceBarBelow ? Self.headerHeight : 0) }
    }

    private func updateBackground() {
        layer?.backgroundColor = queryColors.result.cgColor
    }
}
