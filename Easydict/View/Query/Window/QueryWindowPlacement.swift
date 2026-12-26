//
//  QueryWindowPlacement.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Keeps the most recent click and the destination viewport separate. A capture can end
/// on a different display than the one on which its shortcut was invoked.
@MainActor
final class QueryWindowPlacement {
    // MARK: Internal

    private(set) var visibleFrame = NSScreen.main?.visibleFrame ?? .zero

    var lastPoint: CGPoint = .zero {
        didSet { QueryWindowMetrics.shared.updateScreen(screen) }
    }

    func use(_ display: NSScreen) {
        QueryWindowMetrics.shared.updateScreen(display)
        visibleFrame = display.visibleFrame
    }

    func followsMouse(_ type: QueryWindowType) -> Bool {
        switch type {
        case .fixed: config.fixedWindowPosition == .mouse
        case .mini: config.miniWindowPosition == .mouse
        default: false
        }
    }

    func selectionIconOrigin(_ size: CGSize) -> CGPoint {
        let visible = screen?.visibleFrame ?? visibleFrame
        let mouse = NSEvent.mouseLocation
        let point = mouse == .zero ? .zero : CGPoint(x: mouse.x + 18, y: mouse.y - 12)
        let frame = CGRect(x: point.x, y: point.y - size.height, width: size.width, height: size.height)
        var origin = QueryWindowGeometry.fitting(frame, in: visible).origin
        // At the horizontal edges a clamped icon could hover itself before the user moves.
        if origin.x <= visible.minX { origin.x = visible.minX + 50 }
        if origin.x >= visible.maxX - size.width { origin.x = visible.maxX - size.width - 50 }
        return origin
    }

    func topLeft(for window: QueryWindow, avoidingSelectionIcon: Bool) -> CGPoint {
        let type = window.windowType
        guard type == .fixed || type == .mini else { return CGPoint(x: 100, y: 500) }
        let position = type == .fixed ? config.fixedWindowPosition : config.miniWindowPosition
        visibleFrame = screen?.visibleFrame ?? visibleFrame
        switch position {
        case .right:
            return CGPoint(x: visibleFrame.maxX - window.frame.width, y: visibleFrame.maxY)
        case .center:
            return CGPoint(
                x: visibleFrame.midX - window.frame.width / 2,
                y: visibleFrame.midY + window.frame.height / 2
            )
        case .former:
            let savedFrame = QueryWindowMetrics.shared.frame(for: type)
            let saved = type == .fixed ? config.formerFixedScreenVisibleFrame : config.formerMiniScreenVisibleFrame
            let center = CGPoint(x: savedFrame.midX, y: savedFrame.midY)
            if let display = NSScreen.screens.first(where: { $0.visibleFrame.contains(center) }) {
                visibleFrame = display.visibleFrame
            } else if !saved.isEmpty,
                      let display = NSScreen.screens
                          .filter({ $0.visibleFrame.intersects(saved) })
                          .max(by: { lhs, rhs in
                              let lhsArea = lhs.visibleFrame.intersection(saved)
                              let rhsArea = rhs.visibleFrame.intersection(saved)
                              return lhsArea.width * lhsArea.height < rhsArea.width * rhsArea.height
                          }) {
                visibleFrame = display.visibleFrame
            }
            return QueryWindowGeometry.topLeft(savedFrame)
        default:
            let mouse = NSEvent.mouseLocation
            guard avoidingSelectionIcon, mouse != .zero else { return mouse }
            return CGPoint(x: mouse.x + 23, y: mouse.y - 12)
        }
    }

    func place(_ window: QueryWindow, at top: CGPoint, allowingGrowth: Bool) {
        let frame = window.frame
        let bottom = CGPoint(x: top.x, y: top.y - frame.height)
        let proposed = CGRect(origin: bottom, size: frame.size)
        window.setFrame(QueryWindowGeometry.fitting(proposed, in: visibleFrame), display: true)
        window.resultGrowthAnchor = allowingGrowth && !window.isPinned ? QueryWindowGeometry.topLeft(window.frame) : nil
    }

    // MARK: Private

    private let config = AppConfiguration.shared

    private var screen: NSScreen? { QueryWindowGeometry.screen(at: lastPoint) }
}
