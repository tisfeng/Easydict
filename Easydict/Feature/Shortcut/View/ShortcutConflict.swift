//
//  ShortcutConflict.swift
//  Easydict
//
//  Created by tisfeng on 2025/8/25.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation
import SwiftUI

// MARK: - ShortcutConflict

struct ShortcutConflict: Identifiable {
    let shortcut: String
    let owner: String

    var id: String { shortcut }
}

// MARK: - View

extension View {
    func shortcutConflictAlert(_ conflict: Binding<ShortcutConflict?>) -> some View {
        alert(item: conflict) { conflict in
            let title = I18nHelper.localizedString("shortcut.conflict.title \(conflict.shortcut)")
            let message = conflict.owner.isEmpty
                ? nil
                : Text(verbatim: I18nHelper.localizedString("shortcut.conflict.message \(conflict.owner)"))
            return Alert(
                title: Text(verbatim: I18nHelper.localizedString("shortcut.conflict \(title)")),
                message: message,
                dismissButton: .default(Text(verbatim: I18nHelper.localizedString("shortcut.conflict.confirm")))
            )
        }
    }
}
