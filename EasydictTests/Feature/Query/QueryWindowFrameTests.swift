//
//  QueryWindowFrameTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import Testing

// MARK: - QueryWindowFrameTests

/// Creates query windows without showing them and compares their frames with the saved ones.
@MainActor
@Suite("Query Window Frame", .tags(.unit))
struct QueryWindowFrameTests {
    // MARK: Internal

    @Test("A new query window takes the saved frame as its window frame", arguments: [EZWindowType.mini, .fixed])
    func restoresSavedFrame(type: EZWindowType) {
        // A window rounds a fractional frame, so save a whole-point frame instead of the host's own.
        let savedFrame = CGRect(x: 200, y: 200, width: 500, height: 400)
        withSavedFrame(savedFrame, sideBySide: false, type: type) {
            let window = EZBaseQueryWindow(windowType: type)

            #expect(window.frame == EZLayoutManager.shared().windowFrame(with: type))
        }
    }

    @Test(
        "A new side-by-side query window grows a smaller saved frame from its top-left corner before placement",
        arguments: [EZWindowType.mini, .fixed]
    )
    func growsSmallSavedFrameForSideBySideLayout(type: EZWindowType) {
        let savedFrame = CGRect(x: 200, y: 200, width: 500, height: 200)
        withSavedFrame(savedFrame, sideBySide: true, type: type) {
            let layoutManager = EZLayoutManager.shared()
            let restoredFrame = layoutManager.windowFrame(with: type)
            let window = EZBaseQueryWindow(windowType: type)

            // Window placement reads the frame of the new window, so it must already fit two minimum-width
            // columns and the 10 pt spacing between them.
            #expect(window.frame.width == 2 * layoutManager.minimumWindowSize(type).width + 10)
            #expect(window.frame.height > restoredFrame.height)
            #expect(window.frame.minX == restoredFrame.minX)
            #expect(window.frame.maxY == restoredFrame.maxY)
        }
    }

    @Test("Switching a wide open window to side-by-side measures results for the narrower column")
    func layoutSwitchRemeasuresResultsWithoutWindowResize() throws {
        // The window is wider than the two-column minimum, so the switch does not resize it.
        let savedFrame = CGRect(x: 200, y: 200, width: 900, height: 400)
        try withSavedFrame(savedFrame, sideBySide: false, type: .fixed) {
            let window = EZBaseQueryWindow(windowType: .fixed)
            let controller = window.queryViewController
            let frameBeforeSwitch = window.frame
            let layoutKey = windowConfigurationKey(.sideBySideLayout, windowType: .fixed, defaultValue: false)
            Defaults[layoutKey] = true
            controller.perform(NSSelectorFromString("updateWindowConfiguration:"), with: nil)

            #expect(window.frame == frameBeforeSwitch)
            // Web results are measured again when the result column width differs from the last measured width.
            let scrollView = try #require(controller.value(forKey: "scrollView") as? NSScrollView)
            let measuredWidth = try #require(controller.value(forKey: "lastLayoutWidth") as? CGFloat)
            #expect(measuredWidth == scrollView.contentSize.width)
            // The result column takes about half of the window.
            #expect(measuredWidth < savedFrame.width * 0.6)
        }
    }

    // MARK: Private

    /// Runs `body` with `frame` saved for the window type and the side-by-side layout set, then restores both.
    private func withSavedFrame(
        _ frame: CGRect,
        sideBySide: Bool,
        type: EZWindowType,
        _ body: () throws -> ()
    ) rethrows {
        let frameKeyPath: ReferenceWritableKeyPath<EZLayoutManager, CGRect> =
            type == .mini ? \.miniWindowFrame : \.fixedWindowFrame
        let layoutManager = EZLayoutManager.shared()
        let originalFrame = layoutManager[keyPath: frameKeyPath]
        defer { layoutManager[keyPath: frameKeyPath] = originalFrame }
        layoutManager[keyPath: frameKeyPath] = frame

        let layoutKey = windowConfigurationKey(.sideBySideLayout, windowType: type, defaultValue: false)
        let originalLayout = Defaults[layoutKey]
        defer { Defaults[layoutKey] = originalLayout }
        Defaults[layoutKey] = sideBySide

        try body()
    }
}
