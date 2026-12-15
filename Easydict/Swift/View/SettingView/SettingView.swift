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
    case service
    case translation
    case selection
    case screenshot
    case about

    // MARK: Internal

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .general:
            "setting_general"
        case .service:
            "service"
        case .translation:
            "setting.tab.translation"
        case .selection:
            "setting.tab.selection"
        case .screenshot:
            "setting.tab.screenshot"
        case .about:
            "setting.about"
        }
    }

    var icon: SFSymbol {
        switch self {
        case .general:
            .gear
        case .service:
            .briefcase
        case .translation:
            if #available(macOS 14.4, *) {
                .translate
            } else {
                .characterBubble
            }
        case .selection:
            .highlighter
        case .screenshot:
            .viewfinder
        case .about:
            .infoBubble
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

            ServiceTab()
                .tabItem { Label(SettingTab.service.titleKey, systemSymbol: SettingTab.service.icon) }
                .tag(SettingTab.service)

            TranslationTab()
                .tabItem {
                    Label {
                        Text(SettingTab.translation.titleKey)
                    } icon: {
                        if #available(macOS 14.4, *) {
                            Image(systemSymbol: .translate)
                        } else {
                            // Keep the Latin glyph regardless of the user's interface locale.
                            Image(systemSymbol: .characterBubble)
                                .environment(\.locale, Locale(identifier: "en"))
                        }
                    }
                }
                .tag(SettingTab.translation)

            SelectionTab()
                .tabItem {
                    Label(SettingTab.selection.titleKey, systemSymbol: SettingTab.selection.icon)
                }
                .tag(SettingTab.selection)

            ScreenshotTab()
                .tabItem {
                    Label(SettingTab.screenshot.titleKey, systemSymbol: SettingTab.screenshot.icon)
                }
                .tag(SettingTab.screenshot)

            AboutTab()
                .tabItem { Label(SettingTab.about.titleKey, systemSymbol: SettingTab.about.icon) }
                .tag(SettingTab.about)
        }
        .background(
            WindowAccessor(window: $window.didSet(execute: { newWindow in
                configureWindowFrame(for: newWindow)
                DispatchQueue.main.async {
                    configureWindowFrame(for: newWindow)
                }
            }))
        )
        .onAppear {
            let savedTab = SettingTab(rawValue: settingsSelectedTab) ?? .general
            if selection != savedTab {
                selection = savedTab
            }
            configureWindowFrame()
        }
        .onChange(of: selection) { newValue in
            if settingsSelectedTab != newValue.rawValue {
                settingsSelectedTab = newValue.rawValue
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)
        ) { notification in
            guard let changedWindow = notification.object as? NSWindow, changedWindow === window else {
                return
            }
            configureWindowFrame(for: changedWindow)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        ) { _ in
            configureWindowFrame()
        }
    }

    /// Computes a clamped settings window outer frame anchored to the current top-left corner.
    static func targetFrame(from currentFrame: NSRect, visibleFrame: NSRect?) -> NSRect {
        guard let visibleFrame else {
            let originY = currentFrame.maxY - settingsWindowHeight
            return NSRect(
                x: currentFrame.minX,
                y: originY,
                width: settingsWindowWidth,
                height: settingsWindowHeight
            )
        }

        let bounds = visibleFrame.insetBy(dx: screenEdgeInset, dy: screenEdgeInset)
        let effectiveBounds = (bounds.width > 0 && bounds.height > 0) ? bounds : visibleFrame
        let targetWidth = min(settingsWindowWidth, effectiveBounds.width)
        let targetHeight = min(
            settingsWindowHeight,
            floor(visibleFrame.height * maxHeightScreenRatio),
            effectiveBounds.height
        )

        let maxX = max(effectiveBounds.minX, effectiveBounds.maxX - targetWidth)
        let maxY = max(effectiveBounds.minY, effectiveBounds.maxY - targetHeight)
        let targetX = min(max(currentFrame.minX, effectiveBounds.minX), maxX)
        let targetY = min(max(currentFrame.maxY - targetHeight, effectiveBounds.minY), maxY)

        return NSRect(x: targetX, y: targetY, width: targetWidth, height: targetHeight)
    }

    func configureWindowFrame(for targetWindow: NSWindow? = nil) {
        guard let window = targetWindow ?? window else { return }

        // Apply style mask changes before computing/applying the outer frame so removing
        // `.fullSizeContentView` on macOS 27 does not grow the window height afterwards.
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        if #available(macOS 27.0, *) {
            window.styleMask.remove(.fullSizeContentView)
        }
        window.styleMask.remove(.resizable)

        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let newRect = Self.targetFrame(from: window.frame, visibleFrame: visibleFrame)

        if window.frame != newRect {
            window.minSize = .zero
            window.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            window.setFrame(newRect, display: true, animate: false)
        }

        if window.minSize != newRect.size || window.maxSize != newRect.size {
            window.minSize = newRect.size
            window.maxSize = newRect.size
        }
    }

    // MARK: Private

    private static let settingsWindowWidth: CGFloat = 960
    private static let settingsWindowHeight: CGFloat = 800
    private static let screenEdgeInset: CGFloat = 20
    private static let maxHeightScreenRatio: CGFloat = 0.88

    @State private var selection = SettingTab(rawValue: Defaults[.settingsSelectedTab]) ?? .general
    @State private var window: NSWindow?

    @Default(.settingsSelectedTab) private var settingsSelectedTab
}

#Preview {
    SettingView()
}
