//
//  EasydictMainMenu.swift
//  Easydict
//
//  Created by Sharker on 2024/2/4.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

// MARK: - EasydictMainMenu

struct EasydictMainMenu: Commands {
    // MARK: Internal

    var body: some Commands {
        // Shortcuts
        ShortcutCommands(language: language)

        // Override Help
        CommandGroup(replacing: .help) {
            Button(I18nHelper.localizedString("menubar.feedback", language: language)) {
                openURL(AppConstants.issuesURL)
            }
        }

        // Override About
        CommandGroup(replacing: .appInfo) {
            Button {
                HostWindowManager.shared.showAboutWindow()
            } label: {
                Text(verbatim: I18nHelper.localizedString("menubar.about", language: language))
            }
        }

        // Check for updates
        CommandGroup(after: .appInfo, addition: {
            Button {
                AppUpdater.shared.updater.checkForUpdates()
            } label: {
                Text(verbatim: I18nHelper.localizedString("app.check_updates", language: language))
            }
        })
    }

    // MARK: Private

    @Environment(\.openURL) private var openURL
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.current
}

// MARK: EasydictMainMenu.ShortcutCommands

extension EasydictMainMenu {
    struct ShortcutCommands: Commands {
        // MARK: Internal

        let language: AppLanguage

        var body: some Commands {
            // shortcut Commands
            CommandMenu(I18nHelper.localizedString("shortcut.title", language: language)) {
                ForEach(actions) { action in
                    ShortcutMenuItem(action: action, language: language)
                }
            }
        }

        // MARK: Private

        private let actions: [ShortcutAction] = [
            .clearInput,
            .clearAll,
            .toggleAppendMode,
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

// MARK: - ShortcutMenuItem

struct ShortcutMenuItem: View {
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
