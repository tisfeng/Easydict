//
//  ShortcutListSection.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI

// MARK: - ShortcutRows

/// Renders shortcut recorder rows with shared conflict alerting without wrapping in a `Section`.
struct ShortcutRows: View {
    // MARK: Lifecycle

    init(actions: [ShortcutAction]) {
        self.actions = actions
    }

    // MARK: Internal

    var body: some View {
        ForEach(actions) { action in
            KeyHolderRowView(
                action: action,
                shortcutConflict: $shortcutConflict
            )
        }
        .shortcutConflictAlert($shortcutConflict)
    }

    // MARK: Private

    @State private var shortcutConflict: ShortcutConflict?

    private let actions: [ShortcutAction]
}

// MARK: - ShortcutListSection

/// Reusable grouped `Section` displaying shortcut recorders with shared conflict alerting.
struct ShortcutListSection: View {
    // MARK: Lifecycle

    init(
        _ headerKey: LocalizedStringKey? = nil,
        actions: [ShortcutAction]
    ) {
        self.headerKey = headerKey
        self.actions = actions
    }

    // MARK: Internal

    var body: some View {
        Section {
            ShortcutRows(actions: actions)
        } header: {
            if let headerKey {
                Text(headerKey)
            }
        }
    }

    // MARK: Private

    private let headerKey: LocalizedStringKey?
    private let actions: [ShortcutAction]
}

// MARK: - KeyHolderRowView

struct KeyHolderRowView: View {
    let action: ShortcutAction

    @Binding var shortcutConflict: ShortcutConflict?

    var body: some View {
        HStack {
            Text(action.title)
            Spacer()
            KeyHolderWrapper(
                shortcutType: action,
                shortcutConflict: $shortcutConflict,
                accessibilityLabel: action.title
            )
            .frame(width: 150, height: 28)
            .borderedCard()
        }
    }
}
