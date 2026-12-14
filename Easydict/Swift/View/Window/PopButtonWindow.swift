//
//  PopButtonWindow.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/14.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - PopButtonWindow

/// Shows the selection icon without activating Easydict before the query starts.
@objc
final class PopButtonWindow: NSPanel {
    // MARK: Lifecycle

    @objc
    init(onQuery: @escaping () -> ()) {
        self.onQuery = onQuery
        let frame = NSRect(x: 0, y: 0, width: 23, height: 23)
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear

        let button = NSButton(frame: frame)
        button.image = NSImage(named: "blue-white-icon")
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 5
        button.layer?.masksToBounds = true
        button.target = self
        button.action = #selector(queryOnClick)
        contentView = button

        // Track hover even while the source app is frontmost. Clicks use native button tracking.
        button.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag],
            owner: self,
            userInfo: nil
        ))
    }

    // MARK: Internal

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func mouseEntered(with event: NSEvent) {
        let config = MyConfiguration.shared
        guard !config.hideMainWindow || !config.clickQuery else { return }
        logInfo("Selection icon activated by hover")
        onQuery()
    }

    // MARK: Private

    private let onQuery: () -> ()

    @objc
    private func queryOnClick() {
        guard MyConfiguration.shared.hideMainWindow else { return }
        logInfo("Selection icon activated by click")
        onQuery()
    }
}
