//
//  QueryWindowFrameTests.swift
//  EasydictTests
//
//  Created by vvzvlad on 2026/12/06.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import Testing

// MARK: - QueryWindowFrameTests

/// Creates query windows without showing them and checks their frames and the layout of their columns.
@MainActor
@Suite("Query Window Frame", .serialized, .tags(.unit))
struct QueryWindowFrameTests {
    // MARK: Internal

    @Test("A new query window takes the saved frame as its window frame", arguments: [QueryWindowType.mini, .fixed])
    func restoresSavedFrame(type: QueryWindowType) {
        // A window rounds a fractional frame, so save a whole-point frame instead of the host's own.
        let savedFrame = CGRect(x: 200, y: 200, width: 500, height: 400)
        withSavedFrame(savedFrame, sideBySide: false, type: type) {
            let window = QueryWindow(type: type)

            #expect(window.frame == savedFrame)
        }
    }

    @Test(
        "A new side-by-side query window grows a smaller saved frame from its top-left corner before placement",
        arguments: [QueryWindowType.mini, .fixed]
    )
    func growsSmallSavedFrameForSideBySideLayout(type: QueryWindowType) {
        let savedFrame = CGRect(x: 200, y: 200, width: 500, height: 200)
        withSavedFrame(savedFrame, sideBySide: true, type: type) {
            let layoutManager = QueryWindowMetrics.shared
            let restoredFrame = layoutManager.frame(for: type)
            let window = QueryWindow(type: type)

            // Window placement reads the frame of the new window, so it must already fit two minimum-width
            // columns and the 10 pt spacing between them.
            #expect(window.frame.width == 2 * layoutManager.minimum.width + 10)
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
            let window = QueryWindow(type: .fixed)
            let controller = window.controller
            let results = controller.session.results
            results.install([AppleService()])
            let row = try #require(results.rows.first)
            row.result.translatedResults = ["Translation"]
            row.isExpanded = true
            controller.table.remeasure()
            window.setFrame(savedFrame, display: false)
            let frameBeforeSwitch = window.frame
            let widthBeforeSwitch = controller.table.measuredWidth
            let layoutKey = windowConfigurationKey(.sideBySideLayout, windowType: .fixed, defaultValue: false)
            Defaults[layoutKey] = true
            controller.session.results.onReload?()
            controller.view.layoutSubtreeIfNeeded()

            #expect(window.frame == frameBeforeSwitch)
            #expect(results.rows.first === row && row.isExpanded)
            #expect(row.result.translatedResults == ["Translation"])
            // Web results are measured again when the result column width differs from the last measured width.
            let scrollView = controller.table
            let measuredWidth = scrollView.measuredWidth
            #expect(measuredWidth == scrollView.contentSize.width)
            #expect(measuredWidth > 0 && measuredWidth < widthBeforeSwitch)
            // The result column takes about half of the window.
            #expect(measuredWidth < savedFrame.width * 0.6)
        }
    }

    @Test("The side-by-side result column shows the results on a field, and the single column has none")
    func sideBySideResultColumnShowsField() throws {
        // An overlay scroller reaches over the field's right edge.
        try withSideBySideWindow(scrollerStyle: .overlay) { controller in
            let scrollView = controller.table
            let tableView = try #require(controller.table.documentView as? NSTableView)

            // The field lies right below the results, which draw no background over it.
            let fieldView = try #require(controller.view.subviews.first { type(of: $0) == NSView.self })
            let subviews = controller.view.subviews
            let fieldIndex = try #require(subviews.firstIndex(of: fieldView))
            #expect(subviews.firstIndex(of: scrollView) == fieldIndex + 1)
            #expect(!scrollView.drawsBackground)
            #expect(tableView.backgroundColor.alphaComponent == 0)

            // Results are clipped to the rounded field, not to the taller scroll view.
            let mask = try #require(scrollView.layer?.mask as? CAShapeLayer)
            let clipPath = try #require(mask.path)
            let fieldRect = scrollView.convert(fieldView.frame, from: controller.view)
            #expect(clipPath.contains(CGPoint(x: fieldRect.midX, y: fieldRect.midY)))
            #expect(!clipPath.contains(CGPoint(x: fieldRect.midX, y: fieldRect.minY - 1)))
            #expect(!clipPath.contains(CGPoint(x: fieldRect.midX, y: fieldRect.maxY + 1)))
            #expect(!clipPath.contains(CGPoint(x: fieldRect.minX + 1, y: fieldRect.minY + 1)))
            #expect(!clipPath.contains(CGPoint(x: fieldRect.maxX - 1, y: fieldRect.maxY - 1)))
            #expect(!clipPath.contains(CGPoint(x: fieldRect.maxX - 2, y: fieldRect.maxY + 2)))
            // The scroller beside the field stays visible.
            let scroller = try #require(scrollView.verticalScroller).frame
            #expect(clipPath.contains(CGPoint(x: scroller.maxX - 1, y: scroller.midY)))

            Defaults[windowConfigurationKey(.sideBySideLayout, windowType: .fixed, defaultValue: false)] = false
            controller.session.results.onReload?()
            controller.view.layoutSubtreeIfNeeded()

            #expect(scrollView.layer?.mask == nil)
            #expect(fieldView.superview == nil)
            #expect(scrollView.drawsBackground)
            #expect(tableView.backgroundColor.alphaComponent == 1)
        }
    }

    @Test("The side-by-side language bar centers its swap button between the input and result fields")
    func centersSwapButtonBetweenFields() throws {
        try withSideBySideWindow(scrollerStyle: .legacy) { controller in
            let inputField = controller.table.input
            let resultField = try #require(controller.view.subviews.first { type(of: $0) == NSView.self })
            let languageBar = controller.table.language
            let swapButton = try #require(languageBar.subviews.first { type(of: $0) == QueryButton.self })

            // A legacy scroller takes width beside the result field, which the language bar leaves out too.
            let swapFrame = controller.view.convert(swapButton.bounds, from: swapButton)
            #expect(abs(swapFrame.midX - (inputField.frame.maxX + resultField.frame.minX) / 2) <= 0.5)
        }
    }

    @Test("A single side-by-side result fills the result field without scrolling, with its service bar at the bottom")
    func singleSideBySideResultFillsField() throws {
        let service = AppleService()
        try withSideBySideWindow(services: [service]) { controller in
            service.result.translatedResults = ["Translation"]
            try #require(controller.session.results.rows.first { $0.service === service }).isExpanded = true
            let scrollView = controller.table
            let tableView = try #require(controller.table.documentView as? NSTableView)
            tableView.reloadData()
            controller.table.remeasure()
            let window = try #require(controller.view.window)
            let fieldView = try #require(controller.view.subviews.first { type(of: $0) == NSView.self })
            let windowFrame = { (view: NSView) in view.convert(view.bounds, to: nil) }

            // The field follows the window height, and the result row follows the field.
            for height in [400.0, 520] {
                window.setFrame(CGRect(x: 200, y: 200, width: 900, height: height), display: false)
                controller.view.layoutSubtreeIfNeeded()
                let card = try #require(tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
                let bar = try windowFrame(#require(card.subviews.first { $0 is ResultHeaderView }))
                let text = try windowFrame(#require(card.subviews.first { $0 is ResultContentView }))
                let field = windowFrame(fieldView)
                #expect(abs(bar.minY - field.minY) <= 0.5)
                // The result text starts at the top of the field, like the input text, above the bar.
                #expect(abs(text.maxY - field.maxY) <= 0.5)
                #expect(text.minY >= bar.maxY - 0.5)
                // The row is as tall as the field, so it does not scroll.
                #expect(abs(endOfScroll(in: scrollView).y) <= 0.5)
            }
        }
    }

    @Test("A folded side-by-side result keeps its hidden result from taking clicks on its service bar")
    func foldedSideBySideResultDoesNotCoverServiceBar() throws {
        let folded = AppleService()
        try withSideBySideWindow(services: [folded, GoogleService()]) { controller in
            // A folded result keeps its text, so its result view keeps its height.
            folded.result.translatedResults = ["Translation"]
            try #require(controller.session.results.rows.first { $0.service === folded }).isExpanded = false
            let tableView = try #require(controller.table.documentView as? NSTableView)
            tableView.reloadData()
            controller.table.remeasure()
            controller.view.layoutSubtreeIfNeeded()
            let card = try #require(tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let bar = try #require(card.subviews.first { $0 is ResultHeaderView })
            let nameLabel = try #require(bar.subviews.compactMap { $0 as? NSTextField }
                .first { $0.stringValue == folded.name() })
            let resultView = try #require(card.subviews.first { $0 is ResultContentView })

            // The hidden result must not cover the bar or the service name lying over it.
            for target in [bar, nameLabel] {
                let point = target.convert(CGPoint(x: target.bounds.midX, y: target.bounds.midY), to: card.superview)
                let hit = try #require(card.hitTest(point))
                #expect(!hit.isDescendant(of: resultView), "The click lands on \(hit)")
            }
        }
    }

    @Test("Side-by-side results scrolled to the end leave the last service bar at the bottom of the result field")
    func scrolledSideBySideResultsEndAtFieldBottom() throws {
        let services = [AppleService(), GoogleService(), BingService()]
        try withSideBySideWindow(services: services) { controller in
            for service in services {
                service.result.translatedResults = Array(repeating: "Translation", count: 6)
                try #require(controller.session.results.rows.first { $0.service === service }).isExpanded = true
            }
            let scrollView = controller.table
            let tableView = try #require(controller.table.documentView as? NSTableView)
            tableView.reloadData()
            controller.table.remeasure()
            controller.view.layoutSubtreeIfNeeded()
            // The cells measure their results, which the rows then take.
            controller.table.updateHeights()
            controller.view.layoutSubtreeIfNeeded()

            // Scroll as far down as a user can.
            let end = endOfScroll(in: scrollView)
            try #require(end.y > 0, "The results scroll")
            scrollView.contentView.scroll(to: end)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            controller.view.layoutSubtreeIfNeeded()

            let lastRow = tableView.numberOfRows - 1
            let lastCard = try #require(tableView.view(atColumn: 0, row: lastRow, makeIfNecessary: true))
            let bar = try #require(lastCard.subviews.first { $0 is ResultHeaderView })
            let fieldView = try #require(controller.view.subviews.first { type(of: $0) == NSView.self })
            let barBottom = bar.convert(bar.bounds, to: nil).minY
            #expect(abs(barBottom - fieldView.convert(fieldView.bounds, to: nil).minY) <= 0.5)
        }
    }

    @Test("A theme change gives the single-column table the background of the new theme")
    func themeChangeUpdatesSingleColumnBackground() throws {
        try withSavedFrame(CGRect(x: 200, y: 200, width: 500, height: 400), sideBySide: false, type: .fixed) {
            let window = QueryWindow(type: .fixed)
            let controller = window.controller
            let tableView = try #require(controller.table.documentView as? NSTableView)
            let appIsDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            window.appearance = NSAppearance(named: appIsDark ? .aqua : .darkAqua)
            controller.view.layoutSubtreeIfNeeded()
            let newThemeBackground = appIsDark ? QueryColors.light.window : QueryColors.dark.window
            #expect(tableView.backgroundColor == newThemeBackground)
        }
    }

    // MARK: Private

    /// Runs `body` with `frame` saved for the window type and the side-by-side layout set, then restores both,
    /// together with the frame preference that resizing a query window records.
    private func withSavedFrame(
        _ frame: CGRect,
        sideBySide: Bool,
        type: QueryWindowType,
        _ body: () throws -> ()
    ) rethrows {
        let screenKey = type == .mini
            ? Defaults.Keys.formerMiniScreenVisibleFrame : Defaults.Keys.formerFixedScreenVisibleFrame
        let savedScreen = Defaults[screenKey]
        let config = AppConfiguration.shared
        let position = type == .mini ? config.miniWindowPosition : config.fixedWindowPosition
        let placement = position == .former ? QueryWindowManager.shared.placement : nil
        let savedPoint = placement?.lastPoint
        let display = QueryWindowMetrics.shared.screen
        defer {
            if let savedPoint {
                Defaults[screenKey] = savedScreen
                placement?.lastPoint = savedPoint
                QueryWindowMetrics.shared.updateScreen(display)
            }
        }
        let frameKey = Defaults.Keys.windowFrame(for: type)
        let originalRecordedFrame = Defaults[frameKey]
        Defaults[frameKey] = frame
        defer { Defaults[frameKey] = originalRecordedFrame }

        let layoutKey = windowConfigurationKey(.sideBySideLayout, windowType: type, defaultValue: false)
        let originalLayout = Defaults[layoutKey]
        defer { Defaults[layoutKey] = originalLayout }
        Defaults[layoutKey] = sideBySide

        try body()
    }

    /// The clip view origin at the end of the results, as far down as a user can scroll them.
    private func endOfScroll(in scrollView: NSScrollView) -> CGPoint {
        let clipView = scrollView.contentView
        let farBelow = CGRect(origin: CGPoint(x: 0, y: 1_000_000), size: clipView.bounds.size)
        return clipView.constrainBoundsRect(farBelow).origin
    }

    /// Runs `body` with a fixed window switched to the side-by-side layout, showing `services` if given.
    private func withSideBySideWindow(
        scrollerStyle: NSScroller.Style = .overlay,
        services: [QueryService]? = nil,
        _ body: (QueryViewController) throws -> ()
    ) throws {
        try withSavedFrame(CGRect(x: 200, y: 200, width: 900, height: 400), sideBySide: false, type: .fixed) {
            let window = QueryWindow(type: .fixed)
            let controller = window.controller
            let scrollView = controller.table
            scrollView.scrollerStyle = scrollerStyle
            Defaults[windowConfigurationKey(.sideBySideLayout, windowType: .fixed, defaultValue: false)] = true
            if let services {
                controller.session.results.install(services)
            } else {
                controller.session.results.onReload?()
            }
            controller.view.layoutSubtreeIfNeeded()

            // Keep the window, so the controller's view lays out in it.
            try withExtendedLifetime(window) { try body(controller) }
        }
    }
}
