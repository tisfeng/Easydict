//
//  Toast.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Accessibility
import AppKit
import SFSafeSymbols
import SwiftUI

// MARK: - ToastKind

/// Semantic style for transient toast banners.
@objc(EZToastKind)
public enum ToastKind: Int {
    case info
    case success
    case warning
    case error

    // MARK: Internal

    var symbol: SFSymbol {
        switch self {
        case .info:
            .infoCircleFill
        case .success:
            .checkmarkCircleFill
        case .warning:
            .exclamationmarkTriangleFill
        case .error:
            .xmarkCircleFill
        }
    }

    var tint: Color {
        switch self {
        case .info:
            .blue
        case .success:
            .green
        case .warning:
            .orange
        case .error:
            .red
        }
    }

    var defaultDuration: TimeInterval {
        switch self {
        case .info, .success:
            2.0
        case .error, .warning:
            4.0
        }
    }
}

// MARK: - ToastPlacement

/// Target placement strategy for a toast presentation.
enum ToastPlacement {
    case top(screen: NSScreen? = nil)
    case near(point: NSPoint)

    // MARK: Internal

    var isNear: Bool {
        if case .near = self {
            return true
        }
        return false
    }
}

// MARK: - Toast

/// Lightweight non-activating toast API for Swift callers.
enum Toast {
    /// Shows a transient toast banner with optional kind, placement, duration, and accessibility text.
    static func show(
        _ message: String,
        kind: ToastKind = .info,
        placement: ToastPlacement = .top(),
        duration: TimeInterval? = nil,
        accessibilityAnnouncement: String? = nil
    ) {
        Task { @MainActor in
            ToastPresenter.shared.show(
                message: message,
                kind: kind,
                placement: placement,
                duration: duration,
                accessibilityAnnouncement: accessibilityAnnouncement
            )
        }
    }

    /// Shows a compact checkmark HUD near `point` (or the current cursor) for silent copy feedback.
    static func showCopied(
        near point: NSPoint? = nil,
        on screen: NSScreen? = nil,
        duration: TimeInterval = 1.0
    ) {
        Task { @MainActor in
            ToastPresenter.shared.showCopied(near: point, screen: screen, duration: duration)
        }
    }

    /// Immediately dismisses any visible toast.
    static func hide() {
        Task { @MainActor in
            ToastPresenter.shared.hide()
        }
    }
}

// MARK: - EZToastBridge

/// Objective-C bridge exposing the Swift toast subsystem via `Easydict-Swift.h`.
@objc(EZToastBridge)
@objcMembers
public final class EZToastBridge: NSObject {
    /// Shows a banner toast at the top of the active screen.
    public static func showMessage(_ message: String, kind: ToastKind) {
        Toast.show(message, kind: kind)
    }

    /// Shows a banner toast at the top of the specified screen.
    public static func showMessage(_ message: String, kind: ToastKind, screen: NSScreen?) {
        Toast.show(message, kind: kind, placement: .top(screen: screen))
    }

    /// Shows a banner toast at the top of the specified screen with an optional VoiceOver announcement override.
    @objc(showMessage:kind:screen:announcement:)
    public static func showMessage(
        _ message: String,
        kind: ToastKind,
        screen: NSScreen?,
        announcement: String?
    ) {
        Toast.show(
            message,
            kind: kind,
            placement: .top(screen: screen),
            accessibilityAnnouncement: announcement
        )
    }

    /// Shows a banner toast anchored near a global AppKit point.
    public static func showMessage(_ message: String, kind: ToastKind, near point: NSPoint) {
        Toast.show(message, kind: kind, placement: .near(point: point))
    }

    /// Shows an OCR error toast, distinguishing empty-OCR warnings from general errors.
    public static func showOCRError(_ error: NSError, screen: NSScreen?) {
        let isEmptyResult: Bool
        let message: String

        if let queryError = error as? QueryError {
            isEmptyResult = queryError.type == .noResult
            message = isEmptyResult
                ? (queryError.message ?? error.localizedDescription)
                : error.localizedDescription
        } else {
            isEmptyResult = error.domain == "com.izual.Easydict.QueryError"
                && error.code == QueryError.ErrorType.noResult.rawValue
            message = error.localizedDescription
        }

        let kind: ToastKind = isEmptyResult ? .warning : .error
        Toast.show(message, kind: kind, placement: .top(screen: screen))
    }

    /// Shows the compact copied HUD near `point` when `hasPoint` is true, or near the cursor otherwise.
    @objc(showCopiedNear:hasPoint:screen:)
    public static func showCopied(near point: NSPoint, hasPoint: Bool, screen: NSScreen?) {
        Toast.showCopied(near: hasPoint ? point : nil, on: screen)
    }
}

// MARK: - ToastPresenter

@MainActor
private final class ToastPresenter {
    // MARK: Internal

    static let shared = ToastPresenter()

    func show(
        message: String,
        kind: ToastKind,
        placement: ToastPlacement,
        duration: TimeInterval?,
        accessibilityAnnouncement: String?
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let resolvedDuration = resolveDuration(duration ?? kind.defaultDuration)
        guard let targetScreen = resolveScreen(for: placement) else { return }

        let screenID = screenIdentifier(for: targetScreen)
        let signature = Signature.banner(trimmed, kind, screenID: screenID, isNear: placement.isNear)
        if !placement.isNear, shouldCoalesce(signature: signature) {
            scheduleDismiss(for: activeToken, after: resolvedDuration)
            return
        }

        let token = UUID()
        activeToken = token
        lastSignature = signature
        lastShownAt = Date()

        let bannerView = ToastBannerView(message: trimmed, kind: kind)
        panelController.present(bannerView, token: token, on: targetScreen) { size, visibleFrame in
            switch placement {
            case .top:
                ToastLayoutCalculator.topOrigin(panelSize: size, visibleFrame: visibleFrame)
            case let .near(point):
                ToastLayoutCalculator.nearOrigin(
                    panelSize: size,
                    anchorPoint: point,
                    visibleFrame: visibleFrame
                )
            }
        }

        announce(accessibilityAnnouncement ?? trimmed)
        scheduleDismiss(for: token, after: resolvedDuration)
    }

    func showCopied(near point: NSPoint?, screen: NSScreen?, duration: TimeInterval) {
        let anchor = point ?? NSEvent.mouseLocation
        guard let targetScreen = resolveScreen(for: .near(point: anchor), preferredScreen: screen) else {
            return
        }

        let resolvedDuration = resolveDuration(duration)
        let screenID = screenIdentifier(for: targetScreen)
        let signature = Signature.copiedHUD(screenID: screenID)
        if shouldCoalesceCopiedHUD(signature: signature, anchor: anchor) {
            scheduleDismiss(for: activeToken, after: resolvedDuration)
            return
        }

        let token = UUID()
        activeToken = token
        lastSignature = signature
        lastCopiedAnchor = anchor
        lastShownAt = Date()

        panelController.present(ToastCopiedHUDView(), token: token, on: targetScreen) { size, visibleFrame in
            ToastLayoutCalculator.nearOrigin(
                panelSize: size,
                anchorPoint: anchor,
                visibleFrame: visibleFrame
            )
        }

        announce(String(localized: "toast.copied_to_clipboard"))
        scheduleDismiss(for: token, after: resolvedDuration)
    }

    func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        let token = activeToken
        activeToken = nil
        lastSignature = nil
        lastCopiedAnchor = nil
        lastShownAt = nil
        panelController.dismiss(token: token)
    }

    // MARK: Private

    private enum Signature: Equatable {
        case banner(String, ToastKind, screenID: UInt32?, isNear: Bool)
        case copiedHUD(screenID: UInt32?)
    }

    private let panelController = ToastPanelController()
    private let coalesceInterval: TimeInterval = 0.4

    private var activeToken: UUID?
    private var dismissTask: Task<(), Never>?
    private var lastSignature: Signature?
    private var lastCopiedAnchor: NSPoint?
    private var lastShownAt: Date?

    private func resolveDuration(_ duration: TimeInterval) -> TimeInterval {
        guard duration.isFinite else { return 4.0 }
        return min(max(duration, 0.5), 30.0)
    }

    private func resolveScreen(
        for placement: ToastPlacement,
        preferredScreen: NSScreen? = nil
    )
        -> NSScreen? {
        if let preferredScreen,
           let matchedScreen = NSScreen.screens.first(where: { $0.isSameScreen(preferredScreen) }) {
            return matchedScreen
        }
        switch placement {
        case let .top(screen):
            if let screen,
               let matchedScreen = NSScreen.screens.first(where: { $0.isSameScreen(screen) }) {
                return matchedScreen
            }
            return NSScreen.currentMouseScreen() ?? NSScreen.main ?? NSScreen.screens.first
        case let .near(point):
            return NSScreen.screens.first { $0.frame.contains(point) }
                ?? NSScreen.currentMouseScreen()
                ?? NSScreen.main
                ?? NSScreen.screens.first
        }
    }

    private func screenIdentifier(for screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func shouldCoalesce(signature: Signature) -> Bool {
        guard activeToken != nil,
              let lastSignature,
              lastSignature == signature,
              let lastShownAt else {
            return false
        }
        return Date().timeIntervalSince(lastShownAt) < coalesceInterval
    }

    private func shouldCoalesceCopiedHUD(signature: Signature, anchor: NSPoint) -> Bool {
        guard shouldCoalesce(signature: signature),
              let lastCopiedAnchor else {
            return false
        }
        return hypot(anchor.x - lastCopiedAnchor.x, anchor.y - lastCopiedAnchor.y) <= 4.0
    }

    private func scheduleDismiss(for token: UUID?, after duration: TimeInterval) {
        dismissTask?.cancel()
        guard let token else { return }

        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finishAutoDismiss(token: token)
        }
    }

    private func finishAutoDismiss(token: UUID) {
        guard token == activeToken else { return }
        dismissTask = nil
        activeToken = nil
        lastSignature = nil
        lastCopiedAnchor = nil
        lastShownAt = nil
        panelController.dismiss(token: token)
    }

    private func announce(_ text: String) {
        if #available(macOS 14.0, *) {
            AccessibilityNotification.Announcement(text).post()
        } else {
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: text,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }
}
