//
//  ToastContentView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI

// MARK: - ToastBannerView

/// Compact translucent banner view used for transient toast messages.
struct ToastBannerView: View {
    let message: String
    let kind: ToastKind

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemSymbol: kind.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(kind.tint)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - ToastCopiedHUDView

/// Minimal checkmark HUD shown near the action anchor when silent OCR copies text.
struct ToastCopiedHUDView: View {
    var body: some View {
        Image(systemSymbol: .checkmark)
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(.green)
            .frame(width: 40, height: 40)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.regularMaterial)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityLabel(Text("toast.copied_to_clipboard"))
    }
}
