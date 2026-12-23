//
//  MainMenuShortcutCommandItem.swift
//  Easydict
//
//  Created by Sharker on 2024/2/6.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

// MARK: - MainMenuShortcutCommandItem

struct MainMenuShortcutCommandItem: View {
    let action: ShortcutAction
    let language: AppLanguage

    var body: some View {
        Button(I18nHelper.localizedString(action.title, language: language)) {
            action.executeAction()
        }
        .keyboardShortcut(action)

        if action == .toggle || action == .decreaseFontSize {
            Divider()
        }
    }
}
