//
//  ToastPanelController.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SwiftUI

// MARK: - ToastPanelController

/// Manages the non-activating floating panel that renders SwiftUI toast views.
@MainActor
final class ToastPanelController {
    // MARK: Lifecycle

    init() {
        self.panel = ToastPanel()
    }

    // MARK: Internal

    /// Presents a SwiftUI view inside the floating panel on `screen`.
    func present<Content: View>(
        _ content: Content,
        token: UUID,
        on screen: NSScreen,
        originProvider: (CGSize, CGRect) -> CGPoint
    ) {
        activeToken = token

        let visibleFrame = screen.visibleFrame
        let maxWidth = ToastLayoutCalculator.maxContentWidth(for: visibleFrame)
        let maxHeight = max(80, visibleFrame.height * 0.6)

        let hostingController = NSHostingController(rootView: AnyView(content))
        hostingController.sizingOptions = []
        let measuredSize = hostingController.sizeThatFits(
            in: CGSize(width: maxWidth, height: maxHeight)
        )
        let panelSize = CGSize(
            width: max(1, min(ceil(measuredSize.width), maxWidth)),
            height: max(1, min(ceil(measuredSize.height), maxHeight))
        )

        let origin = originProvider(panelSize, visibleFrame)
        let targetFrame = NSRect(origin: origin, size: panelSize)

        panel.contentViewController = hostingController
        panel.setFrame(targetFrame, display: true)
        panel.invalidateShadow()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            return
        }

        let startFrame = NSRect(
            x: targetFrame.origin.x,
            y: targetFrame.origin.y + 6,
            width: targetFrame.width,
            height: targetFrame.height
        )
        panel.alphaValue = 0
        panel.setFrame(startFrame, display: false)
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(targetFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor in
                self?.panel.invalidateShadow()
            }
        }
    }

    /// Dismisses the currently presented panel if `token` still matches the active presentation.
    func dismiss(token: UUID?) {
        if let token, token != activeToken {
            return
        }
        guard panel.isVisible else {
            activeToken = nil
            panel.contentViewController = nil
            return
        }

        let dismissingToken = activeToken
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            finishDismiss(expectedToken: dismissingToken)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                self?.finishDismiss(expectedToken: dismissingToken)
            }
        }
    }

    // MARK: Private

    private let panel: ToastPanel
    private var activeToken: UUID?

    private func finishDismiss(expectedToken: UUID?) {
        guard expectedToken == activeToken else { return }
        activeToken = nil
        panel.orderOut(nil)
        panel.contentViewController = nil
    }
}

// MARK: - ToastPanel

private final class ToastPanel: NSPanel {
    // MARK: Lifecycle

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    // MARK: Internal

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
