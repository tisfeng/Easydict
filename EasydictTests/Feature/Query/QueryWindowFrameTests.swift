//
//  QueryWindowFrameTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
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
        let frameKeyPath: ReferenceWritableKeyPath<EZLayoutManager, CGRect> =
            type == .mini ? \.miniWindowFrame : \.fixedWindowFrame
        let layoutManager = EZLayoutManager.shared()
        let originalFrame = layoutManager[keyPath: frameKeyPath]
        defer { layoutManager[keyPath: frameKeyPath] = originalFrame }
        layoutManager[keyPath: frameKeyPath] = CGRect(x: 200, y: 200, width: 500, height: 400)

        let window = EZBaseQueryWindow(windowType: type)

        #expect(window.frame == layoutManager.windowFrame(with: type))
    }
}
