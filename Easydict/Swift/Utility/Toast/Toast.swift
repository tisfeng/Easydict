//
//  Toast.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import MacToast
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

    var packageKind: MacToast.ToastKind {
        switch self {
        case .info:
            .info
        case .success:
            .success
        case .warning:
            .warning
        case .error:
            .error
        }
    }

    var defaultDuration: Duration {
        switch self {
        case .info, .success:
            .seconds(2)
        case .error, .warning:
            .seconds(4)
        }
    }
}

// MARK: - ToastPlacement

/// Target placement strategy for a toast presentation.
enum ToastPlacement {
    case top(screen: NSScreen? = nil)
    case near(point: NSPoint)

    // MARK: Internal

    var packagePlacement: MacToast.ToastPlacement {
        switch self {
        case let .top(screen):
            .top(screen: screen)
        case let .near(point):
            .near(point: point)
        }
    }
}

// MARK: - Toast

/// App-level toast adapter forwarding presentation requests to `MacToast`.
enum Toast {
    // MARK: Internal

    /// Shows a transient toast banner with optional kind, placement, duration, and accessibility text.
    static func show(
        _ message: String,
        kind: ToastKind = .info,
        placement: ToastPlacement = .top(),
        duration: TimeInterval? = nil,
        accessibilityAnnouncement: String? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let resolvedDuration = resolveDuration(duration) ?? kind.defaultDuration
        let announcement: ToastAnnouncement = if let accessibilityAnnouncement {
            .text(accessibilityAnnouncement)
        } else {
            .automatic
        }
        let coalesceKey: String? = if case .top = placement {
            "banner:\(kind.rawValue):\(trimmed)"
        } else {
            nil
        }

        Task { @MainActor in
            let options = ToastOptions(
                placement: placement.packagePlacement,
                duration: resolvedDuration,
                coalesceKey: coalesceKey,
                announcement: announcement
            )
            ToastCenter.shared.show(trimmed, kind: kind.packageKind, options: options)
        }
    }

    /// Shows a compact checkmark HUD near `point` (or the current cursor) for silent copy feedback.
    static func showCopied(
        near point: NSPoint? = nil,
        on screen: NSScreen? = nil,
        duration: TimeInterval = 1.0
    ) {
        let resolvedDuration = resolveDuration(duration) ?? .seconds(1)
        let copiedText = String(localized: "toast.copied_to_clipboard")

        Task { @MainActor in
            let placement: MacToast.ToastPlacement = if let point {
                .near(point: point, screen: screen)
            } else {
                .cursor(screen: screen)
            }
            let options = ToastOptions(
                placement: placement,
                duration: resolvedDuration,
                coalesceKey: "copied_hud",
                announcement: .text(copiedText)
            )
            ToastCenter.shared.show(options: options) {
                ToastIconHUDView(
                    systemImage: SFSymbol.checkmark.rawValue,
                    tint: .green,
                    accessibilityLabel: copiedText
                )
            }
        }
    }

    /// Immediately dismisses any visible toast.
    static func hide() {
        Task { @MainActor in
            ToastCenter.shared.dismissAll()
        }
    }

    // MARK: Private

    private static func resolveDuration(_ duration: TimeInterval?) -> Duration? {
        guard let duration else { return nil }
        guard duration.isFinite else { return .seconds(4) }
        return .seconds(min(max(duration, 0.5), 30.0))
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
