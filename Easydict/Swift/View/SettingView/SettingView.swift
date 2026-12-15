//
//  SettingView.swift
//  Easydict
//
//  Created by Kyle on 2023/12/29.
//  Copyright © 2023 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI

// MARK: - SettingTab

enum SettingTab: Int {
    case general
    case service
    case disabled
    case advanced
    case shortcut
    case privacy
    case favorites
    case about
}

// MARK: - SettingView

struct SettingView: View {
    // MARK: Internal

    var body: some View {
        TabView(selection: $selection) {
            GeneralTab()
                .tabItem { Label("setting_general", systemSymbol: .gear) }
                .tag(SettingTab.general)

            ServiceTab()
                .tabItem { Label("service", systemSymbol: .briefcase) }
                .tag(SettingTab.service)

            FavoritesTab()
                .tabItem { Label("favorites.tab", systemSymbol: .star) }
                .tag(SettingTab.favorites)

            DisabledAppTab()
                .tabItem { Label("disabled_app_list", systemSymbol: .nosign) }
                .tag(SettingTab.disabled)

            ShortcutTab()
                .tabItem { Label("shortcut", systemSymbol: .commandSquare) }
                .tag(SettingTab.shortcut)

            AdvancedTab()
                .tabItem { Label("advanced", systemSymbol: .gearshape2) }
                .tag(SettingTab.advanced)

            PrivacyTab()
                .tabItem { Label("privacy", systemSymbol: .handRaisedSquare) }
                .tag(SettingTab.privacy)

            AboutTab()
                .tabItem { Label("setting.about", systemSymbol: .infoBubble) }
                .tag(SettingTab.about)
        }
        .frame(minWidth: 640, minHeight: 360)
        .background(
            WindowAccessor(window: $window.didSet(execute: { _ in
                updateTitleBar()
            }))
        )
        .onChange(of: selection) { _ in
            updateTitleBar()
        }
    }

    // MARK: Private

    @State private var selection = SettingTab.general
    @State private var window: NSWindow?

    private func updateTitleBar() {
        // macOS 27: keep the sidebar below the title bar by removing the
        // .fullSizeContentView style SwiftUI applies. Older macOS versions are unaffected.
        // Refer: https://github.com/tisfeng/Easydict/pull/1258#issuecomment-5186918247
        if #available(macOS 27.0, *) {
            window?.styleMask.remove(.fullSizeContentView)
        }
    }
}

#Preview {
    SettingView()
}
