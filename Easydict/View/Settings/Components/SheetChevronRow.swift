//
//  SheetChevronRow.swift
//  Easydict
//
//  Created by tisfeng on 2026/10/18.
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI

// MARK: - SettingRowLabel

/// Clean label with a primary title and optional secondary description.
struct SettingRowLabel: View {
    let titleKey: LocalizedStringKey
    var subtitleKey: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titleKey)
            if let subtitleKey {
                Text(subtitleKey)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - SettingsSheetWidth

enum SettingsSheetWidth: CGFloat {
    case compact = 560
    case standard = 640
    case wide = 680
}

extension View {
    /// Keep settings sheets within the visible screen, including sheets with custom footers.
    func settingsSheetFrame(width: SettingsSheetWidth, height: CGFloat?) -> some View {
        let visibleFrame = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame
        let maxWidth = visibleFrame.map { max(420, $0.width - 80) } ?? width.rawValue
        let maxHeight = visibleFrame.map { max(320, min(600, floor($0.height * 0.72))) } ?? 600
        return frame(width: min(width.rawValue, maxWidth), height: height.map { min($0, maxHeight) })
            .frame(minHeight: height == nil ? 260 : nil, maxHeight: height == nil ? maxHeight : nil)
    }
}

// MARK: - ModalSheetContainer

/// Standardized modal sheet wrapper with an optional header and bottom-right Done button.
struct ModalSheetContainer<Content: View>: View {
    // MARK: Lifecycle

    init(
        titleKey: LocalizedStringKey? = nil,
        width: SettingsSheetWidth = .standard,
        height: CGFloat? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.titleKey = titleKey
        self.width = width
        self.height = height
        self.content = content
    }

    // MARK: Internal

    var body: some View {
        VStack(spacing: 0) {
            if let titleKey {
                Text(titleKey)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                Divider()
            }

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Spacer()
                Button("setting.sheet.done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .settingsSheetFrame(width: width, height: height)
        .onExitCommand {
            dismiss()
        }
    }

    // MARK: Private

    @Environment(\.dismiss) private var dismiss

    private let titleKey: LocalizedStringKey?
    private let width: SettingsSheetWidth
    private let height: CGFloat?
    private let content: () -> Content
}

// MARK: - SheetChevronTextLabel

/// Standard row label used by `SheetChevronRow` convenience initializers.
struct SheetChevronTextLabel: View {
    let titleKey: LocalizedStringKey
    var subtitleKey: LocalizedStringKey?
    var trailingText: String?
    var trailingKey: LocalizedStringKey?

    var body: some View {
        HStack(spacing: 8) {
            SettingRowLabel(titleKey: titleKey, subtitleKey: subtitleKey)

            Spacer(minLength: 8)

            if let trailingText {
                Text(verbatim: trailingText)
                    .foregroundStyle(.secondary)
            } else if let trailingKey {
                Text(trailingKey)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - SheetChevronRow

/// Opens settings in a sheet from a full-width, keyboard-accessible navigation row.
struct SheetChevronRow<Label: View, Content: View>: View {
    // MARK: Internal

    @ViewBuilder var label: () -> Label
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack {
                label()
                Image(systemSymbol: .chevronRight)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $isPresented) {
            content()
                .environment(\.locale, locale)
        }
    }

    // MARK: Private

    @Environment(\.locale) private var locale
    @State private var isPresented = false
}

extension SheetChevronRow {
    /// Creates a standard text navigation row that presents `content` inside `ModalSheetContainer`.
    init<InnerContent: View>(
        _ titleKey: LocalizedStringKey,
        subtitleKey: LocalizedStringKey? = nil,
        trailingText: String? = nil,
        trailingKey: LocalizedStringKey? = nil,
        sheetTitle: LocalizedStringKey? = nil,
        width: SettingsSheetWidth = .standard,
        height: CGFloat? = nil,
        @ViewBuilder content: @escaping () -> InnerContent
    ) where Label == SheetChevronTextLabel, Content == ModalSheetContainer<InnerContent> {
        self.label = {
            SheetChevronTextLabel(
                titleKey: titleKey,
                subtitleKey: subtitleKey,
                trailingText: trailingText,
                trailingKey: trailingKey
            )
        }
        self.content = {
            ModalSheetContainer(
                titleKey: sheetTitle ?? titleKey,
                width: width,
                height: height,
                content: content
            )
        }
    }
}
