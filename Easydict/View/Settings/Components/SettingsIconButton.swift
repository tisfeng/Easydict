//
//  SettingsIconButton.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/30.
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI

// MARK: - SettingsIconButton

/// Accessible icon-only button for settings views with a localized label, tooltip, and optional loading indicator.
struct SettingsIconButton: View {
    // MARK: Lifecycle

    init(
        _ titleKey: LocalizedStringKey,
        systemSymbol: SFSymbol,
        isLoading: Bool = false,
        role: ButtonRole? = nil,
        action: @escaping () -> ()
    ) {
        self.titleKey = titleKey
        self.systemSymbol = systemSymbol
        self.isLoading = isLoading
        self.role = role
        self.action = action
    }

    // MARK: Internal

    var body: some View {
        Button(role: role, action: action) {
            if isLoading {
                Label {
                    Text(titleKey)
                } icon: {
                    ProgressView()
                        .controlSize(.small)
                }
                .labelStyle(.iconOnly)
            } else {
                Label(titleKey, systemSymbol: systemSymbol)
                    .labelStyle(.iconOnly)
            }
        }
        .help(titleKey)
    }

    // MARK: Private

    private let titleKey: LocalizedStringKey
    private let systemSymbol: SFSymbol
    private let isLoading: Bool
    private let role: ButtonRole?
    private let action: () -> ()
}

// MARK: - SettingsIconMenu

/// Accessible icon-only menu trigger for settings views with a localized label and tooltip.
struct SettingsIconMenu<Content: View>: View {
    // MARK: Lifecycle

    init(
        _ titleKey: LocalizedStringKey,
        systemSymbol: SFSymbol,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.titleKey = titleKey
        self.systemSymbol = systemSymbol
        self.content = content
    }

    // MARK: Internal

    var body: some View {
        Menu {
            content()
        } label: {
            Label(titleKey, systemSymbol: systemSymbol)
                .labelStyle(.iconOnly)
        }
        .help(titleKey)
    }

    // MARK: Private

    private let titleKey: LocalizedStringKey
    private let systemSymbol: SFSymbol
    private let content: () -> Content
}
