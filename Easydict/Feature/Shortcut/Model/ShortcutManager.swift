//
//  ShortcutManager.swift
//  Easydict
//
//  Created by Sharker on 2024/1/20.
//  Copyright © 2024 izual. All rights reserved.

import AppKit
import Defaults
import Foundation
import Magnet

// MARK: - ShortcutManager

class ShortcutManager {
    static let shared = ShortcutManager()

    var conflictingShortcutTitle = ""

    func setupShortcut() {
        // Set default shortcuts for first launch
        if Defaults[.firstLaunch] {
            Defaults[.firstLaunch] = false
            setDefaultShortcutKeys()
        }

        // Bind global shortcut actions
        setupGlobalShortcutActions()
    }
}

// MARK: - Update Menu action

extension ShortcutManager {
    /// Update shortcut menu
    func updateMenu(_ action: ShortcutAction) {
        let shortcutTitle = I18nHelper.localizedString(action.title)
        let menuTitle = I18nHelper.localizedString("shortcut.title")
        let shortcutMenu = NSApp.mainMenu?.items.first(where: { $0.title == menuTitle })
        let menuItem = shortcutMenu?.submenu?.items.first(where: { $0.title == shortcutTitle })
        menuItem?.keyEquivalent = ""
    }
}
