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

    static func banner(_ message: String, kind: ToastKind, near point: NSPoint) {
        Toast.show(message, kind: kind, at: .near(point: point))
    }

    /// Empty OCR results use a warning instead of an error.
    static func showOCRError(_ error: Error, on screen: NSScreen?) {
        let failure = error as NSError
        let isEmpty = failure.domain == "com.izual.Easydict.QueryError"
            && failure.code == QueryError.ErrorType.noResult.rawValue
        let detail = isEmpty ? (error as? QueryError)?.message : nil
        banner(detail ?? error.localizedDescription, kind: isEmpty ? .warning : .error, on: screen)
    }
}
