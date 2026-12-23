//
//  MainMenuShortcutCommand.swift
//  Easydict
//
//  Created by Sharker on 2024/2/4.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

extension EasydictMainMenu {
    struct MainMenuShortcutCommand: Commands {
        // MARK: Internal

        let language: AppLanguage

        var body: some Commands {
            // shortcut Commands
            CommandMenu(I18nHelper.localizedString("shortcut", language: language)) {
                ForEach(actions) { action in
                    MainMenuShortcutCommandItem(action: action, language: language)
                }
            }
        }

        // MARK: Private

        private let actions: [ShortcutAction] = [
            .clearInput,
            .clearAll,
            .replaceNewlineWithSpace,
            .copy,
            .copyFirstResult,
            .focus,
            .play,
            .retry,
            .toggle,
            .pin,
            .hide,
            .increaseFontSize,
            .decreaseFontSize,
            .google,
            .eudic,
            .appleDic,
        ]
    }
}
