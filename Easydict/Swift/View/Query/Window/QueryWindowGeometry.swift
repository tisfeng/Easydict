//
//  QueryWindowGeometry.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// AppKit uses screen coordinates with a bottom-left origin. Query windows grow from their top-left corner.
@objc(EZCoordinateUtils)
final class QueryWindowGeometry: NSObject {
    @MainActor @objc(screenOfMousePosition)
    static var mouseScreen: NSScreen? { screen(at: NSEvent.mouseLocation) }

    @objc(getSafeAreaFrame:inScreenVisibleFrame:)
    static func fitting(_ frame: CGRect, in visible: CGRect) -> CGRect {
        var result = frame
        result.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        result.origin.y = min(frame.minY, visible.maxY)
        if frame.height <= visible.height { result.origin.y = max(result.minY, visible.minY) }
        return result
    }

    @objc(getFrameSafePoint:moveToPoint:inScreenVisibleFrame:)
    static func origin(of frame: CGRect, at point: CGPoint, in visible: CGRect) -> CGPoint {
        fitting(CGRect(origin: point, size: frame.size), in: visible).origin
    }

    @objc(getFrameTopLeftPoint:)
    static func topLeft(_ frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX, y: frame.maxY)
    }

    @MainActor @objc(screenForPoint:)
    static func screen(at point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    @MainActor @objc(screenForRect:)
    static func screen(for frame: CGRect) -> NSScreen? {
        NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
    }
}
