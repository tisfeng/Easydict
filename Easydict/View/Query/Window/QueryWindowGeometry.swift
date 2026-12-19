//
//  QueryWindowGeometry.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// AppKit uses screen coordinates with a bottom-left origin. Query windows grow from their top-left corner.
enum QueryWindowGeometry {
    @MainActor
    static var mouseScreen: NSScreen? { screen(at: NSEvent.mouseLocation) }

    static func fitting(_ frame: CGRect, in visible: CGRect) -> CGRect {
        var result = frame
        result.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        let maxY = visible.maxY - frame.height
        if frame.height <= visible.height {
            result.origin.y = min(max(frame.minY, visible.minY), maxY)
        } else {
            result.origin.y = maxY
        }
        return result
    }

    static func origin(of frame: CGRect, at point: CGPoint, in visible: CGRect) -> CGPoint {
        fitting(CGRect(origin: point, size: frame.size), in: visible).origin
    }

    static func topLeft(_ frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX, y: frame.maxY)
    }

    @MainActor
    static func screen(at point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    @MainActor
    static func screen(for frame: CGRect) -> NSScreen? {
        NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
    }
}
