//
//  MainMenuCommand.swift
//  Easydict
//
//  Created by Sharker on 2024/2/4.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

struct EasydictMainMenu: Commands {
    // MARK: Internal

    var body: some Commands {
        // Shortcuts
        MainMenuShortcutCommand(language: language)

        // Override Help
        CommandGroup(replacing: .help) {
            Button(I18nHelper.localizedString("menu_feedback", language: language)) {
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
                MyConfiguration.shared.updater.checkForUpdates()
            } label: {
                Text(verbatim: I18nHelper.localizedString("check_updates", language: language))
            }
        })
    }

    // MARK: Private

    @Environment(\.openURL) private var openURL
    @AppStorage(languagePreferenceLocalKey) private var language = I18nHelper.shared.languageType
}
