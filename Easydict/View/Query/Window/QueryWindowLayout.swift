//
//  QueryWindowLayout.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - ResultGrowth

/// In a single update, a batch result takes precedence over incremental changes.
enum ResultGrowth: Int {
    case none
    case incremental
    case batch
}

// MARK: - QueryWindowLayout

/// Coalesces content measurements and drives the anchored two-stage window growth policy.
@MainActor
final class QueryWindowLayout {
    // MARK: Lifecycle

    init(table: QueryTable) {
        self.table = table
        table.onResize = { [weak self] growth in self?.schedule(growth) }
    }

    // MARK: Internal

    weak var window: QueryWindow?

    func reset() {
        pendingGrowth = .none
        stage = .initial
    }

    func windowDidResize() {
        guard !applying, abs(table.contentSize.width - table.measuredWidth) >= 0.5 else { return }
        table.remeasure()
    }

    func schedule(_ growth: ResultGrowth = .none) {
        if growth.rawValue > pendingGrowth.rawValue { pendingGrowth = growth }
        dirty = true
        guard let window, !applying, !scheduled else { return }
        guard window.isVisible, !window.inLiveResize else {
            apply(animated: false)
            return
        }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            scheduled = false
            if dirty { apply() }
        }
    }

    func apply(animated: Bool = true) {
        guard let window, !applying else { return }
        applying = true
        dirty = false
        if table.sideBySide {
            pendingGrowth = .none
            window.applyColumnMinimum()
            window.contentView?.layoutSubtreeIfNeeded()
            table.updateHeights()
            applying = false
            restoreFocusIfNeeded(window)
            return
        }
        let growth = pendingGrowth
        pendingGrowth = .none
        table.layoutSubtreeIfNeeded()
        table.updateHeights()
        let measured = table.measuredHeight
        let frame = targetFrame(window, contentHeight: measured, growth: growth)
        let old = window.frame
        if abs(frame.minX - old.minX) <= 0.5, abs(frame.minY - old.minY) <= 0.5,
           abs(frame.width - old.width) <= 0.5, abs(frame.height - old.height) <= 0.5 {
            limit(window, from: frame.height, to: frame.height)
            applying = false
            return
        }
        limit(window, from: min(old.height, frame.height), to: max(old.height, frame.height))
        let animate = animated && window.isVisible && !window.inLiveResize
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if window.resultGrowthAnchor != nil {
            window.resultGrowthAnchor = QueryWindowGeometry.topLeft(frame)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? 0.18 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            if animate {
                window.animator().setFrame(frame, display: false)
            } else {
                window.setFrame(frame, display: true)
            }
        } completionHandler: { [weak self, weak window] in
            Task { @MainActor [weak self, weak window] in
                guard let self, let window else { return }
                if !table.sideBySide { limit(window, from: frame.height, to: frame.height) }
                table.updateHeights()
                applying = false
                restoreFocusIfNeeded(window)
                windowDidResize()
                if dirty || abs(table.measuredHeight - measured) >= 0.5 { apply() }
            }
        }
    }

    // MARK: Private

    private let table: QueryTable
    private let titleHeight: CGFloat = 28
    private let metrics = QueryWindowMetrics.shared
    private var applying = false
    private var scheduled = false
    private var dirty = false
    private var pendingGrowth = ResultGrowth.none
    private var stage = QueryWindowStreamingStage.initial

    private func targetFrame(_ window: QueryWindow, contentHeight: CGFloat, growth: ResultGrowth) -> CGRect {
        guard let screen = window.screen ?? QueryWindowGeometry.screen(for: window.frame) else { return window.frame }
        let visible = screen.visibleFrame
        let maximum = metrics.maximum(on: screen).height
        let insets = table.contentInsets
        var height = min(max(contentHeight, metrics.minimum.height) + insets.top + insets.bottom + titleHeight, maximum)
        var top = QueryWindowGeometry.topLeft(window.frame)
        if let anchor = window.resultGrowthAnchor,
           abs(top.x - anchor.x) > 0.5 || abs(top.y - anchor.y) > 0.5 {
            window.resultGrowthAnchor = nil
        }
        let canMove = window.resultGrowthAnchor != nil && !window.isPinned
        var available = top.y - visible.minY
        if canMove, growth == .incremental {
            let next = QueryWindowStreamingGrowth.calculate(
                contentHeight: height, availableHeight: available, visibleScreenHeight: visible.height,
                maximumWindowHeight: maximum, stage: stage
            )
            top.y += next.viewportHeight - available
            available = next.viewportHeight
            stage = next.stage
        }
        if !canMove || growth != .batch {
            height = min(height, max(available, metrics.minimum.height + titleHeight))
        }
        let frame = CGRect(x: top.x, y: top.y - height, width: window.frame.width, height: height)
        return QueryWindowGeometry.fitting(frame, in: visible)
    }

    private func limit(_ window: NSWindow, from low: CGFloat, to high: CGFloat) {
        window.minSize = CGSize(width: metrics.minimum.width, height: low)
        window.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: high)
    }

    private func restoreFocusIfNeeded(_ window: NSWindow) {
        guard window.isKeyWindow, table.input.window === window else { return }
        let responder = window.firstResponder
        if responder == nil || responder === window || responder === window.contentView {
            window.makeFirstResponder(table.input.visibleTextView)
        }
    }
}
