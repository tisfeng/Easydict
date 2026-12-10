//
//  ToastLayoutCalculatorTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - ToastLayoutCalculatorTests

@Suite("Toast Layout Calculator", .tags(.utilities, .unit))
struct ToastLayoutCalculatorTests {
    @Test("Caps banner max width on normal screens and shrinks on narrow screens")
    func maxContentWidthBounds() {
        let standardFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        #expect(ToastLayoutCalculator.maxContentWidth(for: standardFrame) == 420)

        let narrowFrame = CGRect(x: 0, y: 0, width: 320, height: 480)
        #expect(ToastLayoutCalculator.maxContentWidth(for: narrowFrame) == 272)

        let tinyFrame = CGRect(x: 0, y: 0, width: 120, height: 200)
        #expect(ToastLayoutCalculator.maxContentWidth(for: tinyFrame) == 72)
    }

    @Test("Positions top banner inside secondary screen with negative origin and notch inset")
    func topOriginOnSecondaryScreen() {
        // Secondary display positioned to the left of main display with menu/notch visibleFrame.
        let secondaryVisibleFrame = CGRect(x: -1920, y: 80, width: 1920, height: 1000)
        let panelSize = CGSize(width: 280, height: 52)

        let origin = ToastLayoutCalculator.topOrigin(
            panelSize: panelSize,
            visibleFrame: secondaryVisibleFrame
        )

        #expect(origin.x == -1100)
        #expect(origin.y == 1012)
        #expect(origin.x >= secondaryVisibleFrame.minX + 16)
        #expect(origin.x + panelSize.width <= secondaryVisibleFrame.maxX - 16)
        #expect(origin.y + panelSize.height <= secondaryVisibleFrame.maxY - 16)
    }

    @Test("Flips and clamps near-anchor HUD when overflowing right or bottom edge")
    func nearOriginOverflowFlipAndClamp() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1280, height: 760)
        let panelSize = CGSize(width: 240, height: 48)

        // Anchor near bottom-right corner forces flipping to top-left of cursor, clamped inside bounds.
        let bottomRightAnchor = CGPoint(x: 1265, y: 55)
        let flippedOrigin = ToastLayoutCalculator.nearOrigin(
            panelSize: panelSize,
            anchorPoint: bottomRightAnchor,
            visibleFrame: visibleFrame
        )

        #expect(flippedOrigin.x == 1011)
        #expect(flippedOrigin.y == 69)
        #expect(flippedOrigin.x >= visibleFrame.minX + 12)
        #expect(flippedOrigin.x + panelSize.width <= visibleFrame.maxX - 12)
        #expect(flippedOrigin.y >= visibleFrame.minY + 12)
        #expect(flippedOrigin.y + panelSize.height <= visibleFrame.maxY - 12)
    }

    @Test("Clamps oversized panel safely within tiny visible frame")
    func oversizedPanelClamp() {
        let tinyFrame = CGRect(x: 100, y: 100, width: 180, height: 80)
        let largePanel = CGSize(width: 220, height: 120)

        let topOrigin = ToastLayoutCalculator.topOrigin(
            panelSize: largePanel,
            visibleFrame: tinyFrame
        )
        let nearOrigin = ToastLayoutCalculator.nearOrigin(
            panelSize: largePanel,
            anchorPoint: CGPoint(x: 150, y: 140),
            visibleFrame: tinyFrame
        )

        #expect(topOrigin == CGPoint(x: 80, y: 80))
        #expect(nearOrigin == CGPoint(x: 80, y: 80))
    }
}
