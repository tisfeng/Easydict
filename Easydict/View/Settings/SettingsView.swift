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

    @MainActor @ViewBuilder
    func content(showHTTP: Binding<Bool>, selectServices: @escaping () -> ()) -> some View {
        switch self {
        case .general:
            GeneralTab {
                showHTTP.wrappedValue = true
                selectServices()
            }
        case .service:
            ServiceTab(showHTTP: showHTTP)
        case .translation:
            TranslationTab()
        case .selection:
            SelectionTab()
        case .screenshot:
            ScreenshotTab()
        case .about:
            AboutTab()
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
        TabView(selection: selection) {
            ForEach(SettingsTab.allCases) { tab in
                tab.content(showHTTP: $showHTTP) { selection.wrappedValue = .service }
                    .tabItem { tab.tabItemLabel }
                    .tag(tab)
            }
        }
        .background(WindowAccessor(window: $window))
        .onAppear {
            configureWindowFrame()
            drainPendingPluginPackages()
        }
        .onChange(of: window) {
            configureWindowFrame()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .openPluginPackage)
                .receive(on: DispatchQueue.main)
        ) { notification in
            if let url = notification.userInfo?[UserInfoKey.pluginPackageURL] as? URL {
                _ = PluginManager.shared.consumePendingOpenedPackageURLs()
                presentPluginInstall(for: url)
            } else {
                drainPendingPluginPackages()
            }
        }
        .sheet(item: $pendingInstallPackage) { item in
            PluginInstallView(sourceURL: item.url)
                .environment(\.locale, locale)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification, object: window)
        ) { _ in
            configureWindowFrame()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        ) { _ in
            configureWindowFrame()
        }
    }

    // MARK: Private

    private struct PendingInstallPackage: Identifiable {
        let id = UUID()
        let url: URL
    }

    private static let settingsWindowWidth: CGFloat = 960
    private static let settingsWindowHeight: CGFloat = 720
    private static let screenEdgeInset: CGFloat = 20
    private static let maxHeightScreenRatio: CGFloat = 0.88

    @State private var showHTTP = false
    @State private var window: NSWindow?
    @State private var pendingInstallPackage: PendingInstallPackage?
    @Environment(\.locale) private var locale

    @Default(.settingsSelectedTab) private var settingsSelectedTab

    private var selection: Binding<SettingsTab> {
        Binding(
            get: { SettingsTab(rawValue: settingsSelectedTab) ?? .general },
            set: { settingsSelectedTab = $0.rawValue }
        )
    }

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

    private func configureWindowFrame() {
        guard let window else { return }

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

    private func drainPendingPluginPackages() {
        let urls = PluginManager.shared.consumePendingOpenedPackageURLs()
        if let first = urls.last {
            presentPluginInstall(for: first)
        }
    }

    private func presentPluginInstall(for url: URL) {
        settingsSelectedTab = SettingsTab.service.rawValue
        pendingInstallPackage = PendingInstallPackage(url: url)
    }
}

#Preview {
    SettingsView()
}
