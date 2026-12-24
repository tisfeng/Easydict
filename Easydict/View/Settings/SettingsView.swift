//
//  SettingsView.swift
//  Easydict
//
//  Created by Kyle on 2023/12/29.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - SettingsTab

enum SettingsTab: String, CaseIterable, Identifiable {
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
            "setting.tab.general"
        case .service:
            "setting.tab.service"
        case .translation:
            "setting.tab.translation"
        case .selection:
            "setting.tab.selection"
        case .screenshot:
            "setting.tab.screenshot"
        case .about:
            "setting.tab.about"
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
            .cameraViewfinder
        case .about:
            .infoBubble
        }
    }

    @MainActor var tabItemLabel: some View {
        Label {
            Text(titleKey)
        } icon: {
            Image(nsImage: toolbarIcon)
        }
    }

    // MARK: Private

    /// Reuses one `NSImage` instance per tab so `NSToolbarItem` image equality skips redundant
    /// toolbar button updates when switching tabs on 1x external displays (FB26073397).
    @MainActor private static let toolbarIcons: [SettingsTab: NSImage] = Dictionary(
        uniqueKeysWithValues: allCases.map { tab in
            (tab, NSImage(systemSymbol: tab.icon))
        }
    )

    @MainActor private var toolbarIcon: NSImage {
        Self.toolbarIcons[self] ?? NSImage(systemSymbol: icon)
    }
}

// MARK: - SettingsView

struct SettingsView: View {
    // MARK: Internal

    var body: some View {
        TabView(selection: $selection) {
            GeneralTab()
                .tabItem { SettingsTab.general.tabItemLabel }
                .tag(SettingsTab.general)

            ServiceTab()
                .tabItem { SettingsTab.service.tabItemLabel }
                .tag(SettingsTab.service)

            TranslationTab()
                .tabItem { SettingsTab.translation.tabItemLabel }
                .tag(SettingsTab.translation)

            SelectionTab()
                .tabItem { SettingsTab.selection.tabItemLabel }
                .tag(SettingsTab.selection)

            ScreenshotTab()
                .tabItem { SettingsTab.screenshot.tabItemLabel }
                .tag(SettingsTab.screenshot)

            AboutTab()
                .tabItem { SettingsTab.about.tabItemLabel }
                .tag(SettingsTab.about)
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
            let savedTab = SettingsTab(rawValue: settingsSelectedTab) ?? .general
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
    private static let settingsWindowHeight: CGFloat = 720
    private static let screenEdgeInset: CGFloat = 20
    private static let maxHeightScreenRatio: CGFloat = 0.88

    @State private var selection = SettingsTab(rawValue: Defaults[.settingsSelectedTab]) ?? .general
    @State private var window: NSWindow?

    @Default(.settingsSelectedTab) private var settingsSelectedTab

    /// Computes a clamped settings window outer frame anchored to the current top-left corner.
    private static func targetFrame(from currentFrame: NSRect, visibleFrame: NSRect?) -> NSRect {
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
}

#Preview {
    SettingsView()
}
