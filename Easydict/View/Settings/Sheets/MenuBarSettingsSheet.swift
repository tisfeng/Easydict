//
//  MenuBarSettingsSheet.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - MenuBarSettingsSheet

struct MenuBarSettingsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: $hideMenuBarIcon.didSet(execute: { state in
                        if state {
                            if !shortcutsHaveSetuped {
                                Defaults[.hideMenuBarIcon] = false
                                showRefuseAlert = true
                            } else {
                                showHideMenuBarIconAlert = true
                            }
                        }
                    })
                ) {
                    Text("setting.general.menu_bar.hide_icon")
                }

                Picker("setting.general.menu_bar.change_icon", selection: $selectedMenuBarIcon) {
                    ForEach(MenuBarIconType.allCases) { option in
                        Label {
                            Text(option.titleKey)
                        } icon: {
                            Image(option.rawValue)
                                .renderingMode(.template)
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert(I18nHelper.localizedString("setting.general.menu_bar.hide_icon"), isPresented: $showRefuseAlert) {
            Button(I18nHelper.localizedString("common.ok")) {
                showRefuseAlert = false
            }
        } message: {
            Text(verbatim: I18nHelper.localizedString("setting.general.menu_bar.hide_icon.refused"))
        }
        .alert(
            I18nHelper.localizedString("setting.general.menu_bar.hide_icon"),
            isPresented: $showHideMenuBarIconAlert
        ) {
            HStack {
                Button(I18nHelper.localizedString("common.ok")) {
                    showHideMenuBarIconAlert = false
                }
                Button(I18nHelper.localizedString("common.cancel")) {
                    Defaults[.hideMenuBarIcon] = false
                }
            }
        } message: {
            Text(verbatim: I18nHelper.localizedString("setting.general.menu_bar.hide_icon.message"))
        }
    }

    // MARK: Private

    @State private var showRefuseAlert = false
    @State private var showHideMenuBarIconAlert = false

    @Default(.hideMenuBarIcon) private var hideMenuBarIcon
    @Default(.selectedMenuBarIcon) private var selectedMenuBarIcon

    private var shortcutsHaveSetuped: Bool {
        Defaults[.inputShortcut] != nil || Defaults[.selectionShortcut] != nil
    }
}
