//
//  QueryWindowMetrics.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Size constraints and persisted frames for the main, fixed, and mini query windows.
@MainActor
@objc(EZLayoutManager)
final class QueryWindowMetrics: NSObject {
    // MARK: Lifecycle

    private override init() {
        super.init()
        guard let screen else { return }
        let config = MyConfiguration.shared
        for type in [EZWindowType.main, .fixed, .mini] where config.windowFrameWithType(type) == .zero {
            let scale = 1727 / max(1, screen.frame.width)
            let frame = NSRect(
                x: screen.visibleFrame.width / 2, y: screen.visibleFrame.height / 2,
                width: (type == .main ? 500 : 420) * scale, height: minimum.height
            )
            config.setWindowFrame(frame, windowType: type)
        }
    }

    // MARK: Internal

    @objc static let shared = QueryWindowMetrics()

    let minimum = CGSize(width: 360, height: 40)
    @objc private(set) var screen: NSScreen? = NSScreen.main

    @objc(updateScreen:)
    func updateScreen(_ screen: NSScreen?) {
        self.screen = screen ?? NSScreen.main
    }

    @objc(minimumWindowSize:)
    func minimumWindowSize(_ type: EZWindowType) -> CGSize { minimum }

    @objc(maximumWindowSize:)
    func maximumWindowSize(_ type: EZWindowType) -> CGSize {
        maximum(on: screen)
    }

    func maximum(on display: NSScreen?) -> CGSize {
        guard let display = display ?? screen ?? NSScreen.main else { return minimum }
        let size = display.visibleFrame.size
        let fraction = CGFloat(MyConfiguration.shared.maxWindowHeightPercentage) / 100
        return CGSize(width: size.width, height: min(size.height, max(minimum.height, size.height * fraction)))
    }

    @objc(inputViewMinHeight:)
    func inputViewMinHeight(_ type: EZWindowType) -> CGFloat {
        guard MyConfiguration.shared.showInputTextField(key: .inputFieldCellVisible, windowType: type) else { return 0 }
        switch type {
        case .main: return 75
        case .fixed: return 65
        default: return 54
        }
    }

    func inputViewMaxHeight(_ type: EZWindowType) -> CGFloat {
        guard MyConfiguration.shared.showInputTextField(key: .inputFieldCellVisible, windowType: type) else { return 0 }
        if type == .main || type == .fixed, let main = NSScreen.main { return main.frame.height * 0.3 }
        return 75
    }

    @objc(windowFrameWithType:)
    func frame(for type: EZWindowType) -> CGRect {
        MyConfiguration.shared.windowFrameWithType(type)
    }

    @objc(updateWindowFrame:)
    func save(_ window: EZBaseQueryWindow) {
        let config = MyConfiguration.shared
        let type = window.windowType
        let frame = window.frame
        config.setWindowFrame(frame, windowType: type)
        guard (type == .fixed && config.fixedWindowPosition == .former)
            || (type == .mini && config.miniWindowPosition == .former) else { return }
        EZWindowManager.shared().lastPoint = NSPoint(x: frame.midX, y: frame.midY)
        guard let visible = screen?.visibleFrame else { return }
        if type == .fixed {
            config.formerFixedScreenVisibleFrame = visible
        } else {
            config.formerMiniScreenVisibleFrame = visible
        }
    }
}
