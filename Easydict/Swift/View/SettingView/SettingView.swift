//
//  SettingView.swift
//  Easydict
//
//  Created by Kyle on 2023/12/29.
//  Copyright © 2023 izual. All rights reserved.
//

import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - SettingTab

enum SettingTab: String, CaseIterable, Identifiable {
    case general
    case translation
    case screenshot
    case service

    // MARK: Internal

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .general:
            "setting_general"
        case .translation:
            "setting.tab.translation"
        case .screenshot:
            "setting.tab.screenshot_ocr"
        case .service:
            "service"
        }
    }

    var icon: SFSymbol {
        switch self {
        case .general:
            .gearshape
        case .translation:
            .characterBubble
        case .screenshot:
            .viewfinder
        case .service:
            .squareStack3dUp
        }
    }
}

// MARK: - SettingView

struct SettingView: View {
    // MARK: Internal

    var body: some View {
        TabView(selection: $selection) {
            GeneralTab()
                .tabItem { Label(SettingTab.general.titleKey, systemSymbol: SettingTab.general.icon) }
                .tag(SettingTab.general)

            TranslationTab()
                .tabItem {
                    Label(SettingTab.translation.titleKey, systemSymbol: SettingTab.translation.icon)
                }
                .tag(SettingTab.translation)

            ScreenshotTab()
                .tabItem {
                    Label(SettingTab.screenshot.titleKey, systemSymbol: SettingTab.screenshot.icon)
                }
                .tag(SettingTab.screenshot)

            ServiceTab()
                .tabItem { Label(SettingTab.service.titleKey, systemSymbol: SettingTab.service.icon) }
                .tag(SettingTab.service)
        }
        .background(
            WindowAccessor(window: $window.didSet(execute: { _ in
                configureWindowFrame()
            }))
        )
        .onAppear {
            let savedTab = SettingTab(rawValue: settingsSelectedTab) ?? .general
            if selection != savedTab {
                selection = savedTab
            }
        }
        .onChange(of: selection) { newValue in
            if settingsSelectedTab != newValue.rawValue {
                settingsSelectedTab = newValue.rawValue
            }
            configureWindowFrame()
        }
    }

    func configureWindowFrame() {
        guard let window else { return }

        // Disable zoom button, refer: https://stackoverflow.com/a/66039864/8378840
        window.standardWindowButton(.zoomButton)?.isEnabled = false

        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let targetWidth = visibleFrame.map { min(settingsWindowWidth, max(720, $0.width - 40)) }
            ?? settingsWindowWidth
        let targetHeight = visibleFrame.map { min(settingsWindowHeight, max(520, $0.height - 40)) }
            ?? settingsWindowHeight
        let newSize = CGSize(width: targetWidth, height: targetHeight)

        let originalFrame = window.frame
        if originalFrame.size != newSize {
            let newY = originalFrame.origin.y + originalFrame.size.height - newSize.height
            let newRect = NSRect(origin: CGPoint(x: originalFrame.origin.x, y: newY), size: newSize)
            window.setFrame(newRect, display: true, animate: false)
        }

        // macOS 27: keep the sidebar below the title bar by removing the
        // `.fullSizeContentView` style SwiftUI keeps after resize. Older macOS
        // versions are unaffected.
        // Refer: https://github.com/tisfeng/Easydict/pull/1258#issuecomment-5186918247
        if #available(macOS 27.0, *) {
            window.styleMask.remove(.fullSizeContentView)
        }
        window.styleMask.remove(.resizable)
    }

    // MARK: Private

    @State private var selection = SettingTab(rawValue: Defaults[.settingsSelectedTab]) ?? .general
    @State private var window: NSWindow?

    @Default(.settingsSelectedTab) private var settingsSelectedTab

    private let settingsWindowWidth: Double = 960
    private let settingsWindowHeight: Double = 760
}

#Preview {
    SettingView()
}
