//
//  KeyHolderAlterView.swift
//  Easydict
//
//  Created by Sharker on 2024/2/6.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

extension View {
    func shortcutConflictAlert(_ conflict: Binding<ShortcutConfictAlertMessage?>) -> some View {
        alert(item: conflict) { conflict in
            let title = I18nHelper.localizedString("shortcut_confict_title \(conflict.shortcut)")
            let message = conflict.owner.isEmpty
                ? nil
                : Text(verbatim: I18nHelper.localizedString("shortcut_confict_message \(conflict.owner)"))
            return Alert(
                title: Text(verbatim: I18nHelper.localizedString("shortcut_confict \(title)")),
                message: message,
                dismissButton: .default(Text(verbatim: I18nHelper.localizedString("shortcut_confict_confirm")))
            )
        }
    }
}
