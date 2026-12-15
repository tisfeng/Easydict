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

// MARK: - EZToastKind

/// Objective-C toast style bridged via `Easydict-Swift.h`.
@objc
public enum EZToastKind: Int {
    case info
    case success
    case warning
    case error

    // MARK: Internal

    var packageKind: ToastKind {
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
}

// MARK: - AppToast

/// Thin app-specific toast helpers layered over `MacToast`.
@MainActor
enum AppToast {
    /// Shows a top-of-screen banner that coalesces rapid identical messages.
    static func banner(
        _ message: String,
        kind: ToastKind = .info,
        on screen: NSScreen? = nil
    ) {
        let options = ToastOptions(
            placement: .top(screen: screen),
            coalesceKey: "banner:\(kind):\(message.trim())"
        )
        Toast.show(message, kind: kind, options: options)
    }

    /// Shows a compact checkmark HUD near `point` (or the current cursor) for copy feedback.
    static func showCopied(
        near point: NSPoint? = nil,
        on screen: NSScreen? = nil
    ) {
        let placement: ToastPlacement = if let point {
            .near(point: point, screen: screen)
        } else {
            .cursor(screen: screen)
        }
        let options = ToastOptions(
            placement: placement,
            duration: .seconds(1),
            coalesceKey: "copied_hud",
            hasShadow: false
        )
        Toast.show(options: options) {
            ToastIconHUDView(
                systemImage: SFSymbol.checkmark.rawValue,
                tint: .green,
                size: .compact
            )
            .accessibilityLabel(Text("toast.copied_to_clipboard"))
        }
    }
}

// MARK: - EZToastBridge

/// Objective-C bridge exposing the Swift toast helpers via `Easydict-Swift.h`.
@objc(EZToastBridge)
@objcMembers
public final class EZToastBridge: NSObject {
    // MARK: Public

    /// Shows a banner toast at the top of the specified screen.
    public static func showMessage(_ message: String, kind: EZToastKind, screen: NSScreen?) {
        runOnMain {
            AppToast.banner(message, kind: kind.packageKind, on: screen)
        }
    }

    /// Shows a banner toast anchored near a global AppKit point.
    public static func showMessage(_ message: String, kind: EZToastKind, near point: NSPoint) {
        runOnMain {
            Toast.show(message, kind: kind.packageKind, at: .near(point: point))
        }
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
        runOnMain {
            AppToast.banner(message, kind: kind, on: screen)
        }
    }

    /// Shows the compact copied HUD near `point` when `hasPoint` is true, or near the cursor otherwise.
    @objc(showCopiedNear:hasPoint:screen:)
    public static func showCopied(near point: NSPoint, hasPoint: Bool, screen: NSScreen?) {
        runOnMain {
            AppToast.showCopied(near: hasPoint ? point : nil, on: screen)
        }
    }

    // MARK: Private

    private static func runOnMain(_ action: @escaping @MainActor () -> ()) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(action)
        } else {
            Task { @MainActor in
                action()
            }
        }
    }
}
